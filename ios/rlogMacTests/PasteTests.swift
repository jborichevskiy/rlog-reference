import AppKit
import Testing
@testable import rlog

/// Quick capture on the Mac: a screenshot on the clipboard pastes as a photo, text as text.
@MainActor
struct PasteTests {
    private func screenshotPNG() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func editor(with pb: NSPasteboard) -> (NoteTextView, () -> [Data]) {
        var got: [Data] = []
        let tv = NoteTextView(frame: .zero)
        tv.isRichText = false
        tv.pasteboard = pb
        tv.onImages = { got += $0 }
        return (tv, { got })
    }

    @Test func screenshotOnTheClipboardPastesAsAPhoto() {
        let pb = NSPasteboard(name: .init("rlog-test-\(UUID())"))
        pb.clearContents()
        pb.setData(screenshotPNG(), forType: .png)
        let (tv, got) = editor(with: pb)
        let item = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        #expect(tv.validateUserInterfaceItem(item)) // ⌘V is enabled
        tv.paste(nil)
        #expect(got().count == 1)
        #expect(got().first.map { $0.starts(with: [0xFF, 0xD8]) } == true) // a JPEG
        #expect(tv.string.isEmpty)
        pb.releaseGlobally()
    }

    @Test func textPastesAsText() {
        let pb = NSPasteboard(name: .init("rlog-test-\(UUID())"))
        pb.clearContents()
        pb.setString("https://example.com/a", forType: .string)
        let (tv, got) = editor(with: pb)
        tv.paste(nil)
        #expect(got().isEmpty)
        pb.releaseGlobally()
    }
}

@MainActor
struct MarkdownTests {
    @Test func selectionPasteTaskAndUndo() throws {
        let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 340))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        view.isRichText = false
        view.allowsUndo = true
        view.string = "# 🌒\n- [ ] tea\n[[12345678]]"
        let range = (view.string as NSString).range(of: "tea")
        view.setSelectedRange(range)
        view.decorate()
        #expect(view.selectedRange() == range)
        let board = NSPasteboard(name: .init("rlog-test-\(UUID())"))
        defer { board.releaseGlobally() }
        board.setString("**coffee**", forType: .string)
        #expect(view.readSelection(from: board, type: .string))
        #expect(view.string.contains("- [ ] **coffee**"))
        let undo = try #require(view.undoManager)
        view.breakUndoCoalescing()
        undo.undo()
        #expect(view.string.contains("- [ ] tea"))
        #expect(view.toggleTask(at: (view.string as NSString).range(of: "[ ]").location))
        #expect(view.string.contains("- [x] tea"))
        view.decorate()
        undo.undo()
        #expect(view.string == "# 🌒\n- [ ] tea\n[[12345678]]")
    }
}
