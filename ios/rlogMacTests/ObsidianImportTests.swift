import Foundation
import Testing
@testable import rlog

/// Importing an Obsidian vault: what becomes a note, what is left out, and that a second run adds nothing.
@MainActor
struct ObsidianImportTests {
    private func vault(_ files: [String: String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rlog-vault-\(UUID())")
        for (path, text) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return folder
    }

    @Test func onlyPictureEmbedsAreFound() {
        let text = "a ![[Pasted image 1.png]] b\n![[Other note]]\n![[shot.JPG|300]]\n[[link.png]]"
        #expect(ObsidianImport.embeds(in: text).map(\.name) == ["Pasted image 1.png", "shot.JPG"])
    }

    @Test func foundPicturesBecomeEmbedsOnTheirOwnLines() {
        let id = "00000000-0000-0000-0000-000000000001"
        let out = ObsidianImport.rewrite("see ![[a.png]] here\n![[b.png]]", ids: ["a.png": id])
        #expect(out == "see \n![Photo](attachment:\(id))\n here\n![[b.png]]")
    }

    @Test func daysBecomeDailyNotesAndTheRestKeepTheirNames() throws {
        let folder = try vault([
            "2026-11-04.md": "wednesday",
            "2026-W49.md": "week",
            "docs/Plan.md": "plan ![[missing.png]]",
            "Empty.md": "  \n",
            ".obsidian/workspace.md": "hidden",
            "2026-13-40.md": "not a day",
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try AppDatabase(path: ":memory:")
        let plan = try ObsidianImport.scan(folder, db: db)
        #expect(plan.items.map(\.path).sorted() == ["2026-11-04.md", "2026-13-40.md", "2026-W49.md", "Empty.md", "docs/Plan.md"])
        #expect(plan.skipped.map(\.name) == ["Empty"])
        #expect(plan.items.first { $0.name == "Plan" }?.missing == ["missing.png"])
        #expect(try plan.run(db: db) == 4)

        let notes = try db.writer.read { try AppDatabase.notes($0) }
        let daily = try #require(notes.first { $0.dailyDate == "2026-11-04" })
        #expect(daily.id == NoteTarget.daily("2026-11-04").id)
        #expect(daily.title == nil && daily.text == "wednesday" && daily.needsSync)
        #expect(NoteTarget.localDay(daily.createdAt) == "2026-11-04")
        #expect(Set(notes.compactMap(\.title)) == ["2026-W49", "Plan", "2026-13-40"])
        #expect(notes.first { $0.title == "Plan" }?.text == "plan ![[missing.png]]")

        // Again: everything is already here.
        let again = try ObsidianImport.scan(folder, db: db)
        #expect(again.incoming.isEmpty)
        #expect(try again.run(db: db) == 0)
    }
}
