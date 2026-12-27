import AVFoundation
import Observation
import Speech
import UIKit

/// Speech to text on the phone: a mic tap feeding SpeechTranscriber,
/// as rlog's live preview does (ios/rlog/Transcribe/LiveTranscriber.swift).
@Observable
final class Dictation {
    /// Everything heard so far: settled text plus the current guess at the latest words.
    private(set) var text = ""

    @ObservationIgnored private var settled = ""
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var analyzer: SpeechAnalyzer?
    @ObservationIgnored private var input: AsyncStream<AnalyzerInput>.Continuation?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var resultsTask: Task<Void, Never>?

    /// Downloads the speech model if this phone doesn't have it yet, so the first hold works.
    static func prepare() async {
        guard let locale = await locale() else { return }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try? await request.downloadAndInstall()
        }
    }

    private static func locale() async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) { return locale }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    }

    func start() {
        text = ""
        settled = ""
        startTask = Task { [weak self] in
            do {
                try await self?.run()
            } catch {
                self?.stopListening()
            }
        }
    }

    /// Stops listening and returns what was heard, once the last words have settled.
    func finish() async -> String {
        await startTask?.value
        stopListening()
        if let analyzer {
            self.analyzer = nil
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        // The results loop ends once the analyzer has finished; don't wait on it for long.
        let results = resultsTask
        resultsTask = nil
        let waited = Task { await results?.value }
        let limit = Task {
            try? await Task.sleep(for: .seconds(2))
            results?.cancel()
        }
        await waited.value
        limit.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stopListening() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        input?.finish()
        input = nil
    }

    private func run() async throws {
        guard let locale = await Self.locale() else { return }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { return }

        let session = AVAudioSession.sharedInstance()
        // Music keeps playing, quieter, while listening, and comes back up after: a record-only
        // session stops it, and most players don't start again by themselves.
        try session.setCategory(.playAndRecord, mode: .default, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)

        let engine = AVAudioEngine()
        let micFormat = engine.inputNode.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, let converter = AVAudioConverter(from: micFormat, to: format) else { return }
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.start(inputSequence: stream)

        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: micFormat,
                                    block: Self.tap(converter: converter, to: format, into: input))
        engine.prepare()
        try engine.start()
        self.engine = engine
        self.analyzer = analyzer
        self.input = input

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    let words = String(result.text.characters)
                    if result.isFinal {
                        settled += words
                        text = settled
                    } else {
                        text = settled + words
                    }
                }
            } catch {}
        }
    }

    /// Runs on the audio thread: converts each mic buffer to the analyzer's format.
    private nonisolated static func tap(
        converter: AVAudioConverter, to format: AVAudioFormat,
        into input: AsyncStream<AnalyzerInput>.Continuation
    ) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            let ratio = format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
        }
    }
}
