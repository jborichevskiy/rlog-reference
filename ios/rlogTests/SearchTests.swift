import Foundation
import GRDB
import Testing
@testable import rlog

/// The on-device full-text search: what the index matches and how results are highlighted.
@MainActor
struct SearchTests {
    let db: AppDatabase

    init() throws {
        db = try AppDatabase(path: ":memory:")
    }

    @discardableResult
    func add(_ text: String? = nil, transcript: String? = nil, minutesAgo: Double = 0,
             deletion: Capture.Deletion? = nil) throws -> String {
        let date = Date().addingTimeInterval(-minutesAgo * 60)
        let c = Capture(id: newID(), createdAt: date, updatedAt: date, text: text, transcript: transcript,
                        status: .done, deletion: deletion)
        try db.writer.write { try c.insert($0) }
        return c.id
    }

    func search(_ q: String) throws -> [String] {
        try db.writer.read { try AppDatabase.search($0, q) }.map(\.id)
    }

    @Test func matchesWordPrefixesInNoteAndTranscript() throws {
        let note = try add("Borrowed the drill from Dana", minutesAgo: 10)
        let voice = try add(transcript: "Still need the masonry drill bit", minutesAgo: 5)
        try add("Coffee with Sam")

        #expect(try search("dr") == [voice, note]) // newest first
        #expect(try search("DRILL") == [voice, note])
        #expect(try search("mason") == [voice])
        #expect(try search("rill").isEmpty) // word starts only
    }

    @Test func everyWordMustMatch() throws {
        let both = try add("drill bit for the shelf")
        try add("drill for Dana")
        #expect(try search("drill shelf") == [both])
    }

    @Test func indexFollowsEditsAndDeletes() throws {
        let id = try add("first draft")
        try db.updateCapture(id) { $0.transcript = "kitchen shelf" }
        #expect(try search("kitchen") == [id])

        try db.updateCapture(id) { $0.text = "rewritten" }
        #expect(try search("draft").isEmpty)

        _ = try db.writer.write { try Capture.deleteOne($0, key: id) }
        #expect(try search("kitchen").isEmpty)
    }

    @Test func skipsTombstonesKeepsLocalOnly() throws {
        try add("drill gone", deletion: .everywhere)
        let local = try add("drill local", deletion: .remote)
        #expect(try search("drill") == [local])
    }

    @Test func skipsArchived() throws {
        let kept = try add("drill kept", minutesAgo: 1)
        let archived = try add("drill archived")
        try db.updateCapture(archived) { $0.archivedAt = Date() }
        #expect(try search("drill") == [kept])

        try db.updateCapture(archived) { $0.archivedAt = nil }
        #expect(try search("drill") == [archived, kept])
    }

    func addPhoto(to captureId: String) throws -> String {
        let a = Attachment(id: newID(), captureId: captureId, kind: .photo, mime: "image/jpeg",
                           localPath: "\(captureId)/x.jpg", uploaded: true, createdAt: Date())
        try db.writer.write { try a.insert($0) }
        return a.id
    }

    @Test func matchesPhotoCaptions() throws {
        let id = try add("shelf")
        let photo = try addPhoto(to: id)
        let other = try addPhoto(to: id)
        #expect(try search("mug").isEmpty)

        try db.setCaption(photo, "A red mug on a wooden desk")
        try db.setCaption(other, "Masonry drill bits in a case")
        #expect(try search("mug") == [id])
        #expect(try search("shelf masonry") == [id]) // note and caption together

        let c = try db.writer.read { try Capture.fetchOne($0, key: id) }!
        #expect(c.captions == "A red mug on a wooden desk\nMasonry drill bits in a case")
    }

    @Test func captionQueuesARepostWithoutCountingAsAnEdit() throws {
        let id = try add("shelf")
        try db.writer.write { try $0.execute(sql: "UPDATE captures SET synced_updated_at = updated_at") }
        let before = try db.writer.read { try Capture.fetchOne($0, key: id) }!
        #expect(!before.needsSync)

        try db.setCaption(try addPhoto(to: id), "A red mug")
        let after = try db.writer.read { try Capture.fetchOne($0, key: id) }!
        #expect(after.needsSync)
        #expect(after.updatedAt == before.updatedAt)
    }

    @Test func captionKeepsTheModelThatWroteIt() throws {
        let photo = try addPhoto(to: try add("shelf"))
        try db.setCaption(photo, "A red mug", model: "inkling-2-mini")
        #expect(try db.writer.read { try Attachment.fetchOne($0, key: photo) }?.captionModel == "inkling-2-mini")
        // Captioned again by something that doesn't say: the old model no longer applies.
        try db.setCaption(photo, "A blue mug")
        #expect(try db.writer.read { try Attachment.fetchOne($0, key: photo) }?.captionModel == nil)
    }

    @Test func photosWithoutACaptionAreCountedAndListedNewestFirst() throws {
        let id = try add("trip")
        // One from the photo library and one taken in rlog: both wait for the local model.
        func photo(minutesAgo: Double, source: String?) throws -> String {
            let a = Attachment(id: newID(), captureId: id, kind: .photo, mime: "image/heic",
                               localPath: "\(id)/\(newID()).heic", uploaded: true,
                               createdAt: Date().addingTimeInterval(-60 * minutesAgo), source: source)
            try db.writer.write { try a.insert($0) }
            return a.id
        }
        let old = try photo(minutesAgo: 30, source: Attachment.librarySource)
        let new = try photo(minutesAgo: 1, source: nil)

        var counts = try db.writer.read { try AppDatabase.photoCaptionCounts($0) }
        #expect(counts.described == 0 && counts.total == 2)
        #expect(try db.writer.read { try AppDatabase.undescribedPhotos($0) }.map(\.id) == [new, old])

        try db.setCaption(new, "A beach")
        counts = try db.writer.read { try AppDatabase.photoCaptionCounts($0) }
        #expect(counts.described == 1 && counts.total == 2)
        #expect(try db.writer.read { try AppDatabase.undescribedPhotos($0) }.map(\.id) == [old])
        #expect(try db.writer.read { try AppDatabase.undescribedPhotos($0, limit: 0) }.isEmpty)
        // The latest caption comes first, whichever photo is newer.
        try db.setCaption(old, "A receipt", at: Date().addingTimeInterval(5))
        #expect(try db.writer.read { try AppDatabase.recentlyDescribedPhotos($0, limit: 5) }.map(\.id) == [old, new])
        #expect(try db.writer.read { try AppDatabase.recentlyDescribedPhotos($0, limit: 1) }.map(\.id) == [old])
    }

    @Test func localModelCaptionsLoseAnEmptyTextLine() {
        let patio = "A patio beside a stone fireplace, with a laptop on a metal table."
        for empty in ["Text:", "\nText: ", "Text: No readable text", "Text: none", "text: N/A", "There is no readable text.", "Text: No text visible in the photo."] {
            #expect(LocalModel.clean(patio + "\n" + empty) == patio)
        }
        #expect(LocalModel.clean(patio + "\nText: NO PARKING") == patio + "\nText: NO PARKING")
        #expect(LocalModel.clean("A sign with no text.") == "A sign with no text.")
        #expect(LocalModel.clean("<think>hmm</think>\n" + patio) == patio)
    }

    @Test func queryPunctuationIsHarmless() throws {
        let id = try add("3/16 masonry bit, \"the good one\"")
        for q in ["\"", "*", "AND", "OR drill", "(", "3/16", "\"good", "bit*", "NEAR(", "-masonry"] {
            _ = try search(q) // must not throw
        }
        #expect(try search("3/16") == [id])
        #expect(try search("\"good") == [id])
    }

    @Test func highlightsWordPrefixes() {
        let text = "Drilled a hole, then the drill bit snapped. Undrilled wall."
        let hits = SearchExcerpt.matches(in: text, terms: ["dril"]).map { String(text[$0]) }
        #expect(hits == ["Dril", "dril"])
    }

    @Test func excerptStartsNearTheFirstMatch() {
        let text = String(repeating: "nothing here at all ", count: 10) + "the drill bit"
        let excerpt = String(SearchExcerpt.make(text, query: "drill").characters)
        #expect(excerpt.hasPrefix("…"))
        #expect(excerpt.hasSuffix("the drill bit"))
        #expect(excerpt.count < text.count)
        #expect(!excerpt.dropFirst().hasPrefix(" "))

        let short = String(SearchExcerpt.make("a drill", query: "drill").characters)
        #expect(short == "a drill")
    }
}

extension SearchTests {
    @Test func mixedSearchAndAskUseTheSameDestinations() throws {
        let id = try add(transcript: "trail marker")
        let target = NoteTarget.today()
        let daily = try #require(try db.saveNote(target, previous: nil, title: "", text: "trail map"))
        let note = try #require(try db.saveNote(.init(id: newID(), day: nil), previous: nil,
                                               title: "Trailhead", text: "bicycle"))
        try db.writer.read { db in
            let hits = try AppDatabase.search(db, "trai", includeNotes: true)
            #expect(Set(hits.map(\.id)) == [id, daily.id, note.id])
            #expect(try AppDatabase.search(db, "trai").map(\.id) == [id])
            #expect(try AppDatabase.search(db, "tra bic", includeNotes: true).map(\.id) == [note.id])
            #expect(try AppDatabase.search(db, target.day!, includeNotes: true).first?.id == daily.id)
            let refs = hits.map { String($0.id.prefix(8)) }
            let sources = try AppDatabase.captures(db, idPrefixes: refs)
            #expect(Set(sources.map(\.id)) == Set(hits.map(\.id)))
            #expect(sources.first { $0.id == daily.id }?.capture.noteTarget == target)
            #if os(iOS)
            #expect(HomeView.Route.entry(daily) == .note(target))
            #expect(HomeView.Route.entry(try #require(sources.first { $0.id == id }).capture) == .capture(id))
            #endif
        }
        try db.delete(note.id)
        try db.writer.read { db in
            let remaining = try AppDatabase.search(db, "bicy", includeNotes: true)
            let deleted = try AppDatabase.captures(db, idPrefixes: [String(note.id.prefix(8))])
            #expect(remaining.isEmpty)
            #expect(deleted.isEmpty)
        }
    }
}
