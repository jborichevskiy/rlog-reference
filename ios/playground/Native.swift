import AVFoundation
import CoreMotion
import UIKit
import UserNotifications
import WebKit

/// What the phone can do for a page beyond what a browser offers. A page calls
/// `window.native.call(name, args)`; the name picks a verb here and the result goes back as the
/// call's promise. The builder can use every verb and add none: a new one is a change to this file.
/// The list the builder is told about is in agent/src/core/build.ts; keep the two in step.
final class Native: NSObject, WKScriptMessageHandlerWithReply, AVSpeechSynthesizerDelegate {
    weak var webView: WKWebView?
    /// Sends words to the builder as a message (text, in a new conversation or not), or throws
    /// when it may not. Set for the site's pages; the chat page has its own way (ChatPage).
    var send: ((String, Bool) throws -> Void)?
    /// Opens the chat sheet.
    var openChat: () -> Void = {}

    private let voice = AVSpeechSynthesizer()
    private let pedometer = CMPedometer()
    private let activity = CMMotionActivityManager()
    private let dictation = Dictation()
    private var dictating: Task<Void, Never>?

    struct Failure: LocalizedError { let errorDescription: String? }

    /// Defines `window.native` in the page.
    /// WebRTC can open connections the page's policy (connect-src) doesn't govern, so pages don't
    /// get it: the only place a page can send anything is its own origin.
    static let script = """
    for (const k of ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "RTCIceTransport"]) {
      try { Object.defineProperty(window, k, { value: undefined, writable: false, configurable: false }); } catch (e) {}
    }
    window.native = { call: (name, args) => window.webkit.messageHandlers.native.postMessage({ name: name, args: args || {} }) };
    """

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], let name = body["name"] as? String else { return (nil, "expected { name, args }") }
        do {
            return (try await run(name, body["args"] as? [String: Any] ?? [:]), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func run(_ name: String, _ args: [String: Any]) async throws -> Any? {
        switch name {
        case "haptics.tap":
            switch args["style"] as? String {
            case "success": UINotificationFeedbackGenerator().notificationOccurred(.success)
            case "warning": UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case "error": UINotificationFeedbackGenerator().notificationOccurred(.error)
            case "light": UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case "heavy": UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            default: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
            return nil

        case "speech.say":
            guard let text = args["text"] as? String, !text.isEmpty else { throw Failure(errorDescription: "speech.say needs text") }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
            try? AVAudioSession.sharedInstance().setActive(true)
            let utterance = AVSpeechUtterance(string: String(text.prefix(4000)))
            if let rate = args["rate"] as? Double {
                let span = AVSpeechUtteranceMaximumSpeechRate - AVSpeechUtteranceMinimumSpeechRate
                utterance.rate = AVSpeechUtteranceMinimumSpeechRate + span * Float(min(max(rate, 0), 1))
            }
            voice.delegate = self
            voice.speak(utterance)
            return nil
        case "speech.stop":
            voice.stopSpeaking(at: .immediate)
            return nil

        case "dictation.start":
            dictating?.cancel()
            dictation.start()
            // The page hears the words as they come.
            dictating = Task { [weak self] in
                var sent = ""
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, !Task.isCancelled else { return }
                    if dictation.text != sent {
                        sent = dictation.text
                        emit("native:dictation", ["text": sent])
                    }
                }
            }
            return nil
        case "dictation.stop":
            dictating?.cancel()
            dictating = nil
            return ["text": await dictation.finish()]

        case "clipboard.write":
            UIPasteboard.general.string = args["text"] as? String ?? ""
            return nil
        case "clipboard.read":
            return ["text": UIPasteboard.general.string ?? ""]

        case "share.open":
            var items: [Any] = []
            if let text = args["text"] as? String, !text.isEmpty { items.append(text) }
            if let link = (args["url"] as? String).flatMap(URL.init(string:)) { items.append(link) }
            guard !items.isEmpty, let top = Self.topController() else { throw Failure(errorDescription: "share.open needs text or url") }
            let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = top.view
            top.present(sheet, animated: true)
            return nil

        case "notify.send":
            guard let title = args["title"] as? String, !title.isEmpty else { throw Failure(errorDescription: "notify.send needs a title") }
            let content = UNMutableNotificationContent()
            content.title = String(title.prefix(120))
            content.body = String((args["body"] as? String ?? "").prefix(500))
            content.sound = .default
            let after = max(args["after"] as? Double ?? 1, 1)
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content,
                                                trigger: UNTimeIntervalNotificationTrigger(timeInterval: after, repeats: false))
            try await UNUserNotificationCenter.current().add(request)
            return nil

        case "builder.send":
            guard let send else { throw Failure(errorDescription: "Use chat.call(\"send\") here.") }
            let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Failure(errorDescription: "builder.send needs text") }
            try send(String(text.prefix(8000)), args["thread"] as? String == "new")
            return nil
        case "builder.open":
            openChat()
            return nil

        case "steps.history":
            return ["days": try await steps(days: min(max(args["days"] as? Int ?? 7, 1), 7))]
        case "motion.history":
            return ["spans": try await motion(hours: min(max(args["hours"] as? Double ?? 24, 1), 168))]

        default:
            throw Failure(errorDescription: "No such verb: \(name)")
        }
    }

    /// Done speaking: other audio comes back up.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.voice.isSpeaking { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    /// Sends the page a window event, e.g. "native:dictation".
    private func emit(_ event: String, _ detail: [String: String]) {
        guard let json = try? JSONSerialization.data(withJSONObject: detail), let text = String(data: json, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.dispatchEvent(new CustomEvent(\"\(event)\", { detail: \(text) }))")
    }

    /// Steps for each of the last `days` calendar days, today last. The phone keeps a week.
    private func steps(days: Int) async throws -> [[String: Any]] {
        guard CMPedometer.isStepCountingAvailable() else { throw Failure(errorDescription: "This device doesn't count steps") }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let label = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        var out: [[String: Any]] = []
        for back in (0..<days).reversed() {
            guard let start = calendar.date(byAdding: .day, value: -back, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
            let day: [String: Any] = try await withCheckedThrowingContinuation { done in
                pedometer.queryPedometerData(from: start, to: min(end, Date())) { @Sendable data, error in
                    if let error { return done.resume(throwing: error) }
                    done.resume(returning: [
                        "steps": data?.numberOfSteps.intValue ?? 0,
                        "distance_m": data?.distance?.doubleValue ?? 0,
                        "floors_up": data?.floorsAscended?.intValue ?? 0,
                    ])
                }
            }
            out.append(day.merging(["date": start.formatted(label)]) { a, _ in a })
        }
        return out
    }

    /// What the phone thinks he was doing, as spans of one kind of movement each.
    private func motion(hours: Double) async throws -> [[String: Any]] {
        guard CMMotionActivityManager.isActivityAvailable() else { throw Failure(errorDescription: "This device doesn't record motion") }
        let now = Date()
        struct Span: Sendable { let start: Date; let kind: String; let confidence: String }
        let marks: [Span] = try await withCheckedThrowingContinuation { done in
            activity.queryActivityStarting(from: now.addingTimeInterval(-hours * 3600), to: now, to: .main) { @Sendable found, error in
                if let error { return done.resume(throwing: error) }
                done.resume(returning: (found ?? []).map { a in
                    let kind = a.automotive ? "driving" : a.cycling ? "cycling" : a.running ? "running" : a.walking ? "walking" : a.stationary ? "still" : "unknown"
                    let confidence = a.confidence == .high ? "high" : a.confidence == .medium ? "medium" : "low"
                    return Span(start: a.startDate, kind: kind, confidence: confidence)
                })
            }
        }
        let stamp = Date.ISO8601FormatStyle()
        var out: [[String: Any]] = []
        for (i, mark) in marks.enumerated() {
            let end = i + 1 < marks.count ? marks[i + 1].start : now
            // A run of the same kind is one span.
            if let last = out.last, last["kind"] as? String == mark.kind {
                out[out.count - 1]["end"] = end.formatted(stamp)
            } else {
                out.append(["start": mark.start.formatted(stamp), "end": end.formatted(stamp), "kind": mark.kind, "confidence": mark.confidence])
            }
        }
        return out
    }

    private static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}
