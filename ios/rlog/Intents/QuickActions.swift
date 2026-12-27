import UIKit

/// Home-screen quick actions (long-press the app icon): the same starts as the home
/// screen, plus Search. Declared statically in project.yml under UIApplicationShortcutItems.
enum QuickAction {
    private static let prefix = "com.example.rlog."

    static func handle(_ item: UIApplicationShortcutItem) -> Bool {
        let model = AppModel.shared
        switch item.type {
        case prefix + "record": Task { await model.startCapture(withAudio: true) }
        case prefix + "snap": Task { await model.startCapture(withAudio: false, focus: .camera) }
        case prefix + "type": Task { await model.startCapture(withAudio: false, focus: .note) }
        case prefix + "search": model.wantsSearch = true
        default: return false
        }
        return true
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // Cold launch from a quick action: the item arrives here, not in the scene delegate.
        if let item = options.shortcutItem { _ = QuickAction.handle(item) }
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = QuickActionSceneDelegate.self
        return config
    }
}

/// Quick actions while the app is already running (in the background).
final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(QuickAction.handle(shortcutItem))
    }
}
