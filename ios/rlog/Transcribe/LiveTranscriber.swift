import AVFoundation
import Observation
import Speech

/// Live preview of what's being said while recording: a mic tap on its own AVAudioEngine
/// feeding SpeechTranscriber. Display only. The recording itself stays with AVAudioRecorder,
/// and the saved transcript still comes from the finished file (Transcriber), so anything
/// failing here just means no preview.
@Observable
final class LiveTranscriber {
    /// Everything heard so far: settled text plus the current guess at the latest words.
    private(set) var text = ""

    @ObservationIgnored private var settled = ""
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var analyzer: SpeechAnalyzer?
    @ObservationIgnored private var input: AsyncStream<AnalyzerInput>.Continuation?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var resultsTask: Task<Void, Never>?

    /// Call after the recorder has activated the audio session.
    func start() {
        stop()
        resultsTask?.cancel()
        text = ""
        settled = ""
        startTask = Task { [weak self] in
            do {
                try await self?.run()
            } catch {
                Log.event("live", "unavailable: \(error)")
                self?.stop()
            }
        }
    }

    /// Stops listening. The text so far stays until the next `start()`.
    func stop() {
        startTask?.cancel()
        startTask = nil
        if let engine {
            Log.event("live", "stop: removing tap")
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            Log.event("live", "engine stopped")
        }
        engine = nil
        input?.finish()
        input = nil
        // Let the last words settle; the results loop ends once the analyzer finishes.
        if let analyzer {
            Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
        }
        analyzer = nil
    }

    private func run() async throws {
        let locale = try await Transcriber.locale()
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        // No download mid-recording; the first file transcription installs the model.
        guard await AssetInventory.status(forModules: [transcriber]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              !Task.isCancelled else {
            Log.event("live", "not starting (model not installed, no format, or stopped already)")
            return
        }

        let engine = AVAudioEngine()
        let micFormat = engine.inputNode.outputFormat(forBus: 0)
        Log.event("live", "mic \(Int(micFormat.sampleRate)) Hz ×\(micFormat.channelCount) → analyzer \(Int(format.sampleRate)) Hz ×\(format.channelCount)")
        guard micFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: micFormat, to: format) else {
            Log.event("live", "no usable mic format")
            return
        }
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.start(inputSequence: stream)
        guard !Task.isCancelled else {
            Log.event("live", "stopped while the analyzer was starting")
            await analyzer.cancelAndFinishNow()
            return
        }
        Log.event("live", "installing tap")

        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: micFormat,
                                    block: Self.tap(converter: converter, to: format, into: input))
        engine.prepare()
        try engine.start()
        Log.event("live", "engine running")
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
            } catch {
                Log.event("live", "results ended: \(error)")
            }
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
