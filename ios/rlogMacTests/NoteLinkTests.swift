import AppKit
import Testing
@testable import rlog

/// Linking notes with `[[name]]`: finding the link being typed, the one under a click, and the names to offer.
@MainActor
struct NoteLinkTests {
    @Test func aLinkBeingTypedRunsFromItsBracketsToTheCursor() {
        #expect(MarkdownStyle.openWikiLink(in: "see [[Wee", caret: 9) == NSRange(location: 4, length: 5))
        #expect(MarkdownStyle.openWikiLink(in: "see [[", caret: 6) == NSRange(location: 4, length: 2))
        // Closed, on another line, or not a link at all.
        #expect(MarkdownStyle.openWikiLink(in: "see [[Week]] and", caret: 16) == nil)
        #expect(MarkdownStyle.openWikiLink(in: "[[Week\nnext", caret: 11) == nil)
        #expect(MarkdownStyle.openWikiLink(in: "- [ ] task", caret: 10) == nil)
        // Inside a closed link, before its end: still that link, so its name can be changed.
        #expect(MarkdownStyle.openWikiLink(in: "[[Week]]", caret: 4) == NSRange(location: 0, length: 4))
    }

    @Test func aClickFindsTheLinkItLandsOn() {
        let text = "a [[Plan B]] c"
        #expect(MarkdownStyle.wikiLink(in: text, at: 5) == "Plan B")
        #expect(MarkdownStyle.wikiLink(in: text, at: 0) == nil)
        #expect(MarkdownStyle.wikiLink(in: text, at: 13) == nil)
    }

    @Test func namesStartingWithWhatWasTypedComeFirst() throws {
        let db = try AppDatabase(path: ":memory:")
        let now = Date()
        func add(_ title: String?, day: String? = nil, at offset: TimeInterval) throws -> NoteTarget {
            let target = day.map(NoteTarget.daily) ?? NoteTarget(id: newID(), day: nil)
            _ = try db.saveNote(target, previous: nil, title: title ?? "", text: "x", now: now.addingTimeInterval(offset))
            return target
        }
        _ = try add("Weekly review template", at: 0)
        _ = try add("On the weekend", at: 10)
        _ = try add(nil, day: "2026-12-16", at: 20)
        let here = try add("Week notes", at: 30)

        let names = try db.writer.read { try AppDatabase.noteNames($0, matching: "wee", excluding: here.id) }
        #expect(names == ["Weekly review template", "On the weekend"])
        #expect(try db.writer.read { try AppDatabase.noteNames($0, matching: "", excluding: here.id) }.first == "2026-12-16")
        #expect(try db.writer.read { try AppDatabase.noteNames($0, matching: "100%", excluding: here.id) }.isEmpty)
        #expect(try db.writer.read { try AppDatabase.note($0, named: "week NOTES") }?.id == here.id)
        #expect(try db.writer.read { try AppDatabase.note($0, named: "2026-12-16") }?.dailyDate == "2026-12-16")
    }

    @Test func captureTextShowsLinksAndTellsMissingNotesApart() {
        let storage = NSTextStorage(string: "see [[Plan B]] and [[Nowhere]]")
        MarkdownStyle.applyLinks(to: storage, base: [.foregroundColor: NSColor.white], active: nil) { $0 == "Plan B" }
        let there = storage.attribute(.foregroundColor, at: 6, effectiveRange: nil) as? NSColor
        let missing = storage.attribute(.foregroundColor, at: 21, effectiveRange: nil) as? NSColor
        #expect(there == NSColor(Theme.teal))
        #expect(missing == MarkdownStyle.unlinked)
        // The brackets are hidden away from the cursor, and plain text is left alone.
        #expect(storage.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor == .clear)
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .white)
        #expect(String(MarkdownStyle.linked("see [[Plan B]] now").characters) == "see Plan B now")
    }
}
