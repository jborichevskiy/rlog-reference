import AVFoundation
import Observation
import SwiftUI

// MARK: - Photo

/// A capture's photo, loaded off the main thread as a downscaled image.
struct CapturePhoto: View {
    let path: String
    @State private var image: CGImage?
    @State private var arrivals = 0

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Theme.surface.frame(height: 240)
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: "\(arrivals) \(path)") {
            let url = MediaStore.url(for: path)
            image = await Task.detached { ImageFile.thumbnail(at: url, maxEdge: 1400) }.value
        }
        .onMediaArrived(path) { arrivals += 1 }
    }
}

extension View {
    /// Runs `action` when sync brings in the file at `path`, which was missing until then.
    func onMediaArrived(_ path: String, perform action: @escaping () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: MediaStore.fileArrived)) { note in
            if note.object as? String == path { action() }
        }
    }
}

/// A small cropped photo for a feed card. It fills whatever frame it's given.
struct PhotoThumb: View {
    let path: String
    @State private var image: CGImage?
    @State private var arrivals = 0

    var body: some View {
        Theme.fg.opacity(0.08)
            .overlay {
                // The filled image is larger than the frame. Clipping hides the overflow but
                // doesn't stop it taking touches, so it would catch taps meant for the rows
                // above and below.
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill().allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .task(id: "\(arrivals) \(path)") {
                let url = MediaStore.url(for: path)
                image = await Task.detached { ImageFile.thumbnail(at: url, maxEdge: 600) }.value
            }
            .onMediaArrived(path) { arrivals += 1 }
    }
}

// MARK: - Audio

@Observable
final class AudioPlayback: NSObject, AVAudioPlayerDelegate {
    /// Where playback errors go; each app points this at its own error line.
    static var reportError: (String) -> Void = { print($0) }

    private(set) var isPlaying = false
    private(set) var position: TimeInterval = 0
    private var player: AVAudioPlayer?
    private var ticker: Task<Void, Never>?

    func toggle(_ url: URL) {
        if isPlaying { pause(); return }
        do {
            try load(url)
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            player?.play()
            isPlaying = true
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.position = self?.player?.currentTime ?? 0
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        } catch {
            Self.reportError("Can't play audio: \(error.localizedDescription)")
        }
    }

    func pause() {
        player?.pause()
        stopTicking()
    }

    func seek(to fraction: Double, in url: URL) {
        try? load(url)
        guard let p = player else { return }
        p.currentTime = fraction * p.duration
        position = p.currentTime
    }

    private func load(_ url: URL) throws {
        guard player == nil else { return }
        player = try AVAudioPlayer(contentsOf: url)
        player?.delegate = self
    }

    private func stopTicking() {
        isPlaying = false
        ticker?.cancel()
        ticker = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        MainActor.assumeIsolated {
            stopTicking()
            position = 0
        }
    }
}

/// Play/pause, a scrubbable progress bar, and the time.
struct AudioPlayerRow: View {
    let url: URL
    let duration: TimeInterval
    @State private var playback = AudioPlayback()

    var body: some View {
        HStack(spacing: 14) {
            Button { playback.toggle(url) } label: {
                Group {
                    if playback.isPlaying {
                        HStack(spacing: 4) {
                            ForEach(0..<2) { _ in RoundedRectangle(cornerRadius: 1).frame(width: 5, height: 16) }
                        }
                    } else {
                        Image(systemName: "play.fill").font(.system(size: 16))
                    }
                }
                .foregroundStyle(Theme.onSolid)
                .frame(width: 48, height: 48)
                .background(Theme.solid, in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")

            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geo in
                    let fraction = duration > 0 ? min(playback.position / duration, 1) : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.fg.opacity(0.15))
                        Capsule().fill(Theme.fg).frame(width: geo.size.width * fraction)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                        playback.seek(to: max(0, min(1, v.location.x / geo.size.width)), in: url)
                    })
                }
                .frame(height: 6)
                HStack {
                    Text(Duration.seconds(playback.position).formatted(.time(pattern: .minuteSecond)))
                    Spacer()
                    Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                        .foregroundStyle(Theme.muted)
                }
                .font(Theme.font(11))
                .monospacedDigit()
            }
        }
        .onDisappear { playback.pause() }
    }
}
