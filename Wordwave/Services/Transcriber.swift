import AVFoundation
import Foundation
import Speech

enum TranscriberError: Error, LocalizedError {
    case unavailable
    case unsupportedLocale(String)
    case empty
    case unreadableAudio

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "On-device transcription isn't available on this Mac.")
        case .unsupportedLocale(let id): String(localized: "On-device transcription doesn't support \(id).")
        case .empty: String(localized: "No speech recognized.")
        case .unreadableAudio: String(localized: "Couldn't read the audio.")
        }
    }
}

/// On-device speech-to-text using macOS 26 `SpeechAnalyzer` + `SpeechTranscriber`.
actor Transcriber {
    static let localeDefaultsKey = "transcriptionLocale"
    /// Stored value meaning "follow the system language".
    static let automaticLocale = "auto"
    /// Languages offered in the menu. Any other locale SpeechTranscriber supports works if set in defaults.
    static let offeredLocales = ["en-US", "en-GB", "it-IT", "es-ES", "fr-FR", "de-DE", "pt-BR"]

    private var resolvedLocale: (requested: String, locale: Locale)?
    private var installedAssetsFor: Locale?

    func transcribe(fileAt path: String) async throws -> String {
        guard SpeechTranscriber.isAvailable else { throw TranscriberError.unavailable }
        let locale = try await locale()
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)

        if installedAssetsFor != locale {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            installedAssetsFor = locale
        }

        let audioFile = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw TranscriberError.unavailable
        }
        // Start consuming results before feeding audio, so no result is dropped.
        let collector = Task {
            var segments: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let segment = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !segment.isEmpty { segments.append(segment) }
            }
            return segments.joined(separator: " ")
        }
        // Audio is fed by hand rather than through `SpeechAnalyzer(inputAudioFile:)`: see `AudioFileDecoder`.
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (input, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        do {
            try await analyzer.start(inputSequence: input)
            try AudioFileDecoder.decode(audioFile, to: format) { continuation.yield(AnalyzerInput(buffer: $0)) }
            continuation.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            throw error
        }
        let text = try await withTaskCancellationHandler {
            try await collector.value
        } onCancel: {
            collector.cancel()
        }
        withExtendedLifetime(analyzer) {}

        guard !text.isEmpty else { throw TranscriberError.empty }
        return text
    }

    /// For bug reports: the language setting, what it resolves to, and whether its model is on this Mac.
    static func diagnosticSummary() async -> String {
        let stored = UserDefaults.standard.string(forKey: localeDefaultsKey) ?? automaticLocale
        let requested = stored == automaticLocale ? (Locale.preferredLanguages.first ?? "en-US") : stored
        guard SpeechTranscriber.isAvailable else { return "\(stored), unavailable on this Mac" }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: requested)) else {
            return "\(stored) → \(requested), not supported"
        }
        let installed = await SpeechTranscriber.installedLocales.contains(locale)
        return "\(stored) → \(locale.identifier), model \(installed ? "installed" : "not installed yet")"
    }

    private func locale() async throws -> Locale {
        let stored = UserDefaults.standard.string(forKey: Self.localeDefaultsKey) ?? Self.automaticLocale
        let requested = stored == Self.automaticLocale ? (Locale.preferredLanguages.first ?? "en-US") : stored
        if let resolvedLocale, resolvedLocale.requested == requested { return resolvedLocale.locale }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: requested)) else {
            throw TranscriberError.unsupportedLocale(requested)
        }
        resolvedLocale = (requested, locale)
        return locale
    }
}

/// Reads an audio file to its end, converted to the format the analyzer wants.
///
/// WhatsApp's Ogg Opus files often declare a little more audio than the decoder can produce (seen: 20 to 150 ms).
/// Reading that missing tail fails, and `SpeechAnalyzer(inputAudioFile:)` then fails the whole note
/// ("Foundation._GenericObjCError 0", "com.apple.coreaudio.avfaudio -1"). Here a read that fails within the last
/// second of the file ends the audio instead.
enum AudioFileDecoder {
    static func decode(_ file: AVAudioFile, to format: AVAudioFormat, yield: (AVAudioPCMBuffer) throws -> Void) throws {
        let source = file.processingFormat
        let chunk = AVAudioFrameCount(source.sampleRate / 10)
        let tailTolerance = AVAudioFramePosition(source.sampleRate)
        let converter: AVAudioConverter?
        if source == format {
            converter = nil
        } else {
            guard let made = AVAudioConverter(from: source, to: format) else { throw TranscriberError.unreadableAudio }
            made.primeMethod = .none
            converter = made
        }

        while file.framePosition < file.length {
            try Task.checkCancellation()
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk) else {
                throw TranscriberError.unreadableAudio
            }
            do {
                try file.read(into: buffer, frameCount: chunk)
            } catch where file.length - file.framePosition <= tailTolerance {
                break
            }
            guard buffer.frameLength > 0 else { break }
            try yield(converter.map { try convert(buffer, with: $0) } ?? buffer)
        }
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) throws -> AVAudioPCMBuffer {
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw TranscriberError.unreadableAudio
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw error ?? TranscriberError.unreadableAudio }
        return output
    }
}
