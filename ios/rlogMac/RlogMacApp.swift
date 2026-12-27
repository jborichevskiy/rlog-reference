import SwiftUI

/// rlog on the Mac: the same captures as the phone, synced through the hub on the Mac mini.
/// A main window (captures, search, Ask), a window for each note moved out of it, a menu-bar
/// quick capture (⌃⇧R), and Settings.
@main
struct RlogMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = MacModel.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("rlog", id: "main") {
            MainView()
                .environment(model)
                .task { model.launch() }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Note") { model.composing = true }.keyboardShortcut("n")
                Button("Open Note in New Window") { model.popOutNote = true }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.noteFocus == nil)
                Divider()
                Button("Import Obsidian Folder…") {
                    openWindow(id: "main")
                    model.openImport = true
                }
            }
            // In place of the system's own sidebar item, so there's one, with a state the app knows.
            CommandGroup(replacing: .sidebar) {
                Button(model.sidebarShown ? "Hide Sidebar" : "Show Sidebar") { model.toggleSidebar = true }
                    .keyboardShortcut("s", modifiers: [.command, .control])
                Button("Search Everything") {
                    openWindow(id: "main")
                    model.openSearch = true
                }
                .keyboardShortcut("k")
                Button("Back") { model.travel = -1 }.keyboardShortcut("[")
                Button("Forward") { model.travel = 1 }.keyboardShortcut("]")
                Button("Today’s Daily Note") {
                    openWindow(id: "main")
                    model.openToday = true
                }
                .keyboardShortcut("d", modifiers: .option)
                Button(model.noteFocus == true ? "Exit Focus Mode" : "Enter Focus Mode") {
                    model.toggleNoteFocus()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(model.noteFocus == nil)
                Button("Map") { model.openMap = true }.keyboardShortcut("m", modifiers: [.command, .shift])
            }
            CommandMenu("Sync") {
                Button("Sync Now") { model.kick() }.keyboardShortcut("r")
            }
        }

        WindowGroup("Note", id: NoteWindow.id, for: NoteTarget.self) { $target in
            NoteWindow(target: $target)
                .environment(model)
        }
        .defaultSize(width: 720, height: 760)

        Settings {
            MacSettingsView()
                .environment(model)
        }
    }
}

/// Sets up the menu bar and sync at launch, whether or not the main window opens.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Diagnostics.install()
        MenuBar.shared.install(MacModel.shared)
        MacModel.shared.launch()
        AskNotifier.shared.install()
        AskNotifier.shared.onOpen = { id in
            MacModel.shared.openConvo = id
            Self.showMainWindow()
        }
        // Passes tried while the lid was closed fail and back off for minutes; start over on wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in MacModel.shared.kick() }
    }

    /// Brings rlog and its main window forward, reopening the window if it was closed.
    static func showMainWindow() {
        NSApp.activate()
        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true }?.makeKeyAndOrderFront(nil)
    }

    /// Coming forward is when you look, so fetch what the other devices sent meanwhile.
    func applicationDidBecomeActive(_ notification: Notification) {
        MacModel.shared.kick()
    }

    /// Closing the window leaves the app running, so the menu-bar quick capture and ⌃⇧R
    /// keep working. Without this, an app whose only scene is a `Window` quits with it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
