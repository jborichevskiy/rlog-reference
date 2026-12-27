import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Keeps an ask running after its screen is gone, and posts a local notification when it
/// finishes while the app isn't in front. It holds each working `AgentSession` until its
/// turn settles, so the event stream stays open for as long as the app keeps running.
/// On the Mac that is until the app quits. On the phone it is as long as iOS lets the app
/// run in the background: about half a minute, or longer while the location trail is on.
final class AskNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AskNotifier()

    /// Someone tapped a notification: show this conversation.
    var onOpen: (String) -> Void = { _ in }

    private var running: [ObjectIdentifier: AgentSession] = [:]
    #if os(iOS)
    private var background = UIBackgroundTaskIdentifier.invalid
    #endif

    /// Call at launch, so a tap that starts the app is delivered.
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func began(_ session: AgentSession) {
        running[ObjectIdentifier(session)] = session
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        #if os(iOS)
        if background == .invalid {
            background = UIApplication.shared.beginBackgroundTask(withName: "ask") { [weak self] in self?.endBackground() }
        }
        #endif
    }

    /// The turn ended on its own (answered or failed), not by STOP.
    func finished(_ session: AgentSession, turn: AgentTurn) {
        release(session)
        guard !inFront else { return }
        let content = UNMutableNotificationContent()
        content.title = turn.question
        if case .failed(let why) = turn.state {
            content.body = "Didn't finish: \(why)"
        } else {
            let text = AgentAnswer.parse(turn.answer).map(\.text).joined(separator: "\n")
            content.body = text.isEmpty ? "The answer is ready." : String(text.prefix(300))
        }
        content.sound = .default
        if let id = session.id { content.userInfo = ["convo": id] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func release(_ session: AgentSession) {
        running[ObjectIdentifier(session)] = nil
        #if os(iOS)
        if running.isEmpty { endBackground() }
        #endif
    }

    /// The app is what the user is looking at, so the answer is already on screen (or a tap away).
    private var inFront: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        // The menu-bar panel takes the keyboard without making the app active.
        NSApp.keyWindow is NSPanel || NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        #endif
    }

    #if os(iOS)
    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }
    #endif

    // MARK: UNUserNotificationCenterDelegate

    // The completion-handler forms, not the `async` ones: the system needs the handler
    // called on the main thread, and an `async` method here returns on a background one.

    /// Only posted when the app isn't in front, so always show it.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Delivered on the main thread.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        if let id = response.notification.request.content.userInfo["convo"] as? String {
            MainActor.assumeIsolated { AskNotifier.shared.onOpen(id) }
        }
        completionHandler()
    }
}
