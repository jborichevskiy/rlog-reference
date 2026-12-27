import AVFoundation
import Speech

/// On-device transcription of a recorded file with SpeechAnalyzer + SpeechTranscriber.
/// Derived data: callers treat failures as non-fatal (audio is the source of truth).
nonisolated enum Transcriber {
    enum TranscriberError: LocalizedError {
        case unavailable, unsupportedLocale
        var errorDescription: String? {
            switch self {
            case .unavailable: "Speech transcription isn't available on this device."
            case .unsupportedLocale: "No speech model for this language."
            }
        }
    }

    /// The device language if there's a model for it, else US English.
    static func locale(preferring preferred: Locale = .current) async throws -> Locale {
        guard SpeechTranscriber.isAvailable else { throw TranscriberError.unavailable }
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) { return locale }
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) {
            return locale
        }
        throw TranscriberError.unsupportedLocale
    }

    static func transcribe(fileAt url: URL, locale preferred: Locale = .current) async throws -> String {
        let locale = try await locale(preferring: preferred)

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)

        // Downloads the model on first use (needs network once); no-op when installed.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            Log.event("transcr", "downloading the \(locale.identifier) model")
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task {
            var text = AttributedString()
            for try await result in transcriber.results { text += result.text }
            return String(text.characters)
        }
        let file = try AVAudioFile(forReading: url)
        Log.event("transcr", "analyzing \(file.length) frames at \(Int(file.fileFormat.sampleRate)) Hz, \(locale.identifier)")
        do {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
        } catch {
            collector.cancel()
            throw error
        }
        return try await collector.value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
