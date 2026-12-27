import AppKit
import GRDB
import Testing
@testable import rlog

@MainActor
@Suite(.serialized)
struct NoteLayoutTests {
    private func editor(in view: NSView) -> MarkdownTextView? {
        if let editor = view as? MarkdownTextView { return editor }
        for child in view.subviews {
            if let match = editor(in: child) { return match }
        }
        return nil
    }

    @Test func focusCentersEditorInActualWindow() async throws {
        MacModel.shared.composing = true
        try await Task.sleep(for: .milliseconds(500))
        let window = try #require(NSApp.windows.first { $0.contentView.flatMap(editor(in:)) != nil })
        let root = try #require(window.contentView)
        let view = try #require(editor(in: root))
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        let toolbar = window.toolbar?.isVisible
        let initial = view.convert(view.bounds, to: root)
        try await Task.sleep(for: .milliseconds(250))
        #expect(MacModel.shared.noteFocus == false)
        // The test host can be inactive, so invoke the command directly.
        let menu = try #require(NSApp.mainMenu?.items.compactMap(\.submenu).first {
            $0.indexOfItem(withTitle: "Enter Focus Mode") >= 0
        })
        let index = menu.indexOfItem(withTitle: "Enter Focus Mode")
        let command = try #require(menu.item(at: index))
        #expect(command.keyEquivalent == "f")
        #expect(command.keyEquivalentModifierMask == [.command, .shift])
        MacModel.shared.toggleNoteFocus()
        try await Task.sleep(for: .milliseconds(500))
        let frame = view.convert(view.bounds, to: root)
        #expect(view.exitFocus != nil)
        #expect(abs(frame.midX - root.bounds.midX) < 2)
        #expect(window.toolbar?.isVisible != true)
        #expect(window.firstResponder === view)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        try await Task.sleep(for: .milliseconds(500))
        #expect(window.toolbar?.isVisible == toolbar)
        #expect(view.exitFocus == nil)
        #expect(editor(in: root) === view)
        #expect(abs(view.convert(view.bounds, to: root).minX - initial.minX) < 2)
    }

    @Test func dailyShortcutOpensAndRefocusesWithoutCreating() async throws {
        let model = MacModel.shared
        let menu = try #require(NSApp.mainMenu?.items.compactMap(\.submenu).first {
            $0.indexOfItem(withTitle: "Today’s Daily Note") >= 0
        })
        let item = try #require(menu.item(at: menu.indexOfItem(withTitle: "Today’s Daily Note")))
        #expect(item.keyEquivalent == "d")
        #expect(item.keyEquivalentModifierMask == .option)
        let target = NoteTarget.today()
        let before = try await model.db.writer.read { try Capture.fetchOne($0, key: target.id) }
        model.openToday = true
        try await Task.sleep(for: .milliseconds(500))
        let window = try #require(NSApp.windows.first { $0.contentView.flatMap(editor(in:)) != nil })
        let root = try #require(window.contentView)
        let view = try #require(editor(in: root))
        #expect(window.firstResponder === view)
        window.makeFirstResponder(nil)
        model.openToday = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(editor(in: root) === view)
        #expect(window.firstResponder === view)
        let after = try await model.db.writer.read { try Capture.fetchOne($0, key: target.id) }
        #expect(before == after)
    }
}

extension NoteLayoutTests {
    @Test func keyboardTaskAndCenteredCaret() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        let view = MarkdownTextView(frame: scroll.bounds)
        view.isVerticallyResizable = true
        view.isRichText = false
        scroll.documentView = view
        view.string = "tea"
        view.setSelectedRange(NSRange(location: 3, length: 0))
        window.makeFirstResponder(view)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(view.performKeyEquivalent(with: event))
        #expect(view.string == "- [ ] tea")
        view.typewriter = true
        try await Task.sleep(for: .milliseconds(100))
        let caret = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        let line = view.convert(window.convertFromScreen(caret), from: nil)
        #expect(abs(view.visibleRect.midY - line.midY) < 3)
    }
}
