import Foundation
import GRDB
import Testing
@testable import rlog

/// The map's day is refetched when something on it changes, and not for writing in a note.
@MainActor
struct MapObservationTests {
    @Test func typingInANoteDoesNotReloadTheMap() throws {
        let db = try AppDatabase(path: ":memory:")
        let target = NoteTarget(id: newID(), day: nil)
        var saved = try db.saveNote(target, previous: nil, title: "Week", text: "a")
        var fetches = 0
        let observation = ValueObservation.tracking(regions: MapDay.observed) { db -> MapDay in
            fetches += 1
            return try MapDay.fetch(db, for: Date())
        }
        let cancellable = observation.start(in: db.writer, scheduling: .immediate, onError: { _ in }, onChange: { _ in })
        defer { cancellable.cancel() }
        #expect(fetches == 1)

        saved = try db.saveNote(target, previous: saved, title: "Week", text: "ab")
        saved = try db.saveNote(target, previous: saved, title: "Week", text: "abc")
        #expect(fetches == 1)

        // Something the map does show still gets through.
        try db.setArchived(saved!.id, true)
        #expect(fetches == 2)
    }
}
