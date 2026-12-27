import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The menu-bar icon and its New Note panel. Clicking the icon or pressing ⌃⇧R from
/// anywhere toggles it; saving a note closes it. An NSStatusItem rather than SwiftUI's
/// MenuBarExtra, because MenuBarExtra can't be opened from code.
///
/// The panel takes the keyboard without making rlog the active app, so the main window
/// stays where it is (behind other apps, or closed) and the app in front stays in front.
@MainActor
final class MenuBar: NSObject, NSWindowDelegate {
    static let shared = MenuBar()
    /// Posted when the panel closes.
    static let closed = Notification.Name("rlog.menuBar.closed")

    private var item: NSStatusItem?
    private var panel: CapturePanel?
    /// Where the panel's top-left corner sits, kept as its height changes.
    private var anchor = NSPoint.zero
    /// When the panel last closed because something else took the keyboard.
    private var dismissedAt = Date.distantPast
    /// Set while an open panel (PHOTO…) is up, which takes the keyboard without closing this.
    var picking = false

    func install(_ model: MacModel) {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = MenuBarIcon.image
        item.button?.toolTip = "New note (⌃⇧R)"
        item.button?.target = self
        item.button?.action = #selector(clicked)
        self.item = item

        let host = NSHostingController(rootView:
            QuickCapture(place: .menuBar, onDone: { [weak self] in self?.close() })
                .environment(model)
                .frame(width: 380)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.fg.opacity(0.25), lineWidth: 1)))
        host.sizingOptions = [.preferredContentSize]
        let panel = CapturePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.delegate = self
        self.panel = panel

        hotKey = HotKey(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | shiftKey)) { [weak self] in
            self?.toggle()
        }
    }

    private var hotKey: HotKey?

    @objc private func clicked() {
        // The click itself may have just closed the panel by taking the keyboard from it.
        guard Date().timeIntervalSince(dismissedAt) > 0.3 else { return }
        toggle()
    }

    func toggle() {
        if panel?.isVisible == true { close() } else { open() }
    }

    func open() {
        guard let panel, let button = item?.button, let buttonWindow = button.window else { return }
        let icon = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let width = panel.frame.width
        var x = icon.midX - width / 2
        if let screen = buttonWindow.screen?.visibleFrame {
            x = min(max(x, screen.minX + 8), screen.maxX - width - 8)
        }
        anchor = NSPoint(x: x, y: icon.minY - 6)
        panel.setFrameTopLeftPoint(anchor)
        panel.makeKeyAndOrderFront(nil)
        focus()
    }

    /// Puts the cursor in the note.
    func focus() {
        guard let panel, panel.isVisible, let root = panel.contentView else { return }
        panel.makeKey()
        if let note = Self.find(NoteTextView.self, in: root) { panel.makeFirstResponder(note) }
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let v = view as? T { return v }
        for sub in view.subviews { if let v = find(type, in: sub) { return v } }
        return nil
    }

    func close() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        NotificationCenter.default.post(name: Self.closed, object: nil)
    }

    // MARK: NSWindowDelegate

    /// Clicking anywhere else closes it, like a menu.
    func windowDidResignKey(_ notification: Notification) {
        guard !picking, panel?.isVisible == true else { return }
        dismissedAt = Date()
        close()
    }

    /// The panel grows and shrinks with what's in it; keep it hanging from the menu bar.
    func windowDidResize(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        panel.setFrameTopLeftPoint(anchor)
    }
}

/// A borderless panel that can take the keyboard (borderless windows can't by default).
final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// A system-wide hot key through Carbon's RegisterEventHotKey, which needs no
/// accessibility permission and works in the sandbox. Lives as long as the app.
final class HotKey {
    private var ref: EventHotKeyRef?
    private static var actions: [UInt32: () -> Void] = [:]
    private static var installed = false
    private let id: UInt32

    init(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        id = UInt32(Self.actions.count + 1)
        Self.actions[id] = action
        Self.installHandler()
        let hotKeyID = EventHotKeyID(signature: OSType(0x726C_6F67), id: id) // 'rlog'
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
    }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            MainActor.assumeIsolated { HotKey.actions[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
