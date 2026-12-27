import AVFoundation
import CallKit
import Observation

/// AVAudioRecorder wrapper: AAC .m4a, mono, ~64 kbps. Keeps recording when the
/// screen locks (UIBackgroundModes: audio).
@Observable
final class Recorder {
    private(set) var isRecording = false
    /// A phone/FaceTime/VoIP call holds the mic; captures skip audio while this is true.
    private(set) var onCall = false
    /// Called when the system takes the mic mid-recording (e.g. an incoming call).
    @ObservationIgnored var onInterrupted: (() -> Void)?
    private(set) var elapsed: TimeInterval = 0
    /// 0...1, smoothed, for the level meter.
    private(set) var level: Float = 0
    /// What's being said, as it's said. Preview only; see LiveTranscriber.
    let live = LiveTranscriber()

    private var recorder: AVAudioRecorder?
    private var meterTask: Task<Void, Never>?
    @ObservationIgnored private let callObserver = CXCallObserver()
    @ObservationIgnored private lazy var callDelegate = CallDelegate { [weak self] in self?.refreshOnCall() }

    enum RecorderError: LocalizedError {
        case permissionDenied, failedToStart
        var errorDescription: String? {
            switch self {
            case .permissionDenied: "Microphone access is off. Enable it in Settings → rlog."
            case .failedToStart: "Couldn't start recording."
            }
        }
    }

    init() {
        callObserver.setDelegate(callDelegate, queue: .main)
        refreshOnCall()
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.isRecording,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            // Keep what was recorded up to the interruption rather than leaving a paused recorder.
            if let onInterrupted { onInterrupted() } else { self.stop() }
        }
    }

    private func refreshOnCall() {
        onCall = callObserver.calls.contains { !$0.hasEnded }
    }

    func start(to url: URL) async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw RecorderError.permissionDenied }

        let session = AVAudioSession.sharedInstance()
        Log.event("record", "start: session category=\(session.category.rawValue) other audio=\(session.isOtherAudioPlaying)")
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        // Don't leave the session active if anything below fails, or the next attempt inherits it.
        var started = false
        defer { if !started { try? session.setActive(false, options: .notifyOthersOnDeactivation) } }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let r = try AVAudioRecorder(url: url, settings: settings)
        r.isMeteringEnabled = true
        guard r.record() else { throw RecorderError.failedToStart }
        started = true
        recorder = r
        isRecording = true
        elapsed = 0
        Log.event("record", "recording, input \(session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")) \(Int(session.sampleRate)) Hz")
        live.start()

        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Stops and returns the recorded duration in seconds.
    @discardableResult
    func stop() -> TimeInterval {
        guard let r = recorder else { return 0 }
        let duration = r.currentTime
        Log.event("record", "stop at \(String(format: "%.1f", duration))s")
        r.stop()
        Log.event("record", "recorder stopped")
        live.stop()
        Log.event("record", "live preview stopped")
        recorder = nil
        meterTask?.cancel()
        meterTask = nil
        isRecording = false
        level = 0
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            Log.event("record", "session deactivate failed: \(error)")
        }
        return duration
    }

    private func tick() {
        guard let r = recorder else { return }
        r.updateMeters()
        elapsed = r.currentTime
        // dBFS (-160...0) → 0...1 over a useful -50...0 window.
        let db = r.averagePower(forChannel: 0)
        let target = max(0, min(1, (db + 50) / 50))
        level = level * 0.6 + target * 0.4
    }
}

private final class CallDelegate: NSObject, CXCallObserverDelegate {
    let changed: () -> Void
    init(_ changed: @escaping () -> Void) { self.changed = changed }
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) { changed() }
}
