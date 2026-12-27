import Foundation
import GRDB
import Testing
@testable import rlog

/// Sync v2 on the phone: adopting the hub's version of a capture, from a push reply or
/// the change feed.
@MainActor
struct SyncTests {
    private func remote(_ id: String, text: String?, updated: String = "2026-11-05T10:00:00.000Z", rev: String = "r2",
                        archived: String? = nil, deleted: Bool = false,
                        attachments: [APIClient.RemoteCapture.Att] = []) -> APIClient.RemoteCapture {
        .init(id: id, created_at: "2026-11-05T09:00:00.000Z", updated_at: updated, lat: nil, lon: nil, h_accuracy: nil,
              altitude: nil, text: text, transcript: nil, archived_at: archived, rev: rev, deleted: deleted,
              attachments: attachments)
    }

    /// A capture that's in step with the hub at revision r1.
    private func synced(_ db: AppDatabase, text: String = "milk") throws -> Capture {
        let at = parseISO("2026-11-05T09:00:00.000Z")!
        let c = Capture(id: newID(), createdAt: at, updatedAt: at, text: text, status: .done, syncedUpdatedAt: at, rev: "r1")
        try db.writer.write { try c.insert($0) }
        return c
    }

    private func fetch(_ db: AppDatabase, _ id: String) throws -> Capture? {
        try db.writer.read { try Capture.fetchOne($0, key: id) }
    }

    @Test func pulledEditReplacesACleanCopy() throws {
        let db = try AppDatabase(path: ":memory:")
        let c = try synced(db)
        try db.writer.write { try AppDatabase.applyRemote($0, remote(c.id, text: "milk, eggs", archived: "2026-11-05T10:00:00.000Z")) }
        let after = try #require(try fetch(db, c.id))
        #expect(after.text == "milk, eggs")
        #expect(after.archivedAt != nil)
        #expect(after.rev == "r2")
        #expect(!after.needsSync)
    }

    @Test func unpushedEditsAreKeptUntilTheHubMergesThem() throws {
        let db = try AppDatabase(path: ":memory:")
        let c = try synced(db)
        try db.updateCapture(c.id) { $0.text = "mine" }
        try db.writer.write { try AppDatabase.applyRemote($0, remote(c.id, text: "theirs")) }
        let after = try #require(try fetch(db, c.id))
        #expect(after.text == "mine")
        #expect(after.rev == "r1") // the next push still names r1 as its base
        #expect(after.needsSync)
    }

    @Test func pushReplyIsAdoptedUnlessEditedInFlight() throws {
        let db = try AppDatabase(path: ":memory:")
        let c = try synced(db)
        try db.updateCapture(c.id) { $0.text = "mine" }
        let sent = try #require(try fetch(db, c.id))

        // The hub merged it with an archive from the inbox.
        try db.writer.write {
            try AppDatabase.applyRemote($0, remote(c.id, text: "mine", rev: "r3", archived: "2026-11-05T10:00:00.000Z"),
                                        pushed: sent.updatedAt)
        }
        let merged = try #require(try fetch(db, c.id))
        #expect(merged.archivedAt != nil && merged.rev == "r3" && !merged.needsSync)

        // Edited again while the next push was out: the reply doesn't overwrite it.
        try db.updateCapture(c.id) { $0.text = "mine, again" }
        try db.writer.write { try AppDatabase.applyRemote($0, remote(c.id, text: "mine", rev: "r4"), pushed: merged.updatedAt) }
        let after = try #require(try fetch(db, c.id))
        #expect(after.text == "mine, again" && after.rev == "r3" && after.needsSync)
    }

    @Test func deletesArriveButLocalOnlyCopiesStay() throws {
        let db = try AppDatabase(path: ":memory:")
        let gone = try synced(db)
        let kept = try synced(db)
        try db.writer.write { try $0.execute(sql: "UPDATE captures SET deletion = 'remote' WHERE id = ?", arguments: [kept.id]) }
        let removed = try db.writer.write { db in
            [try AppDatabase.applyRemote(db, remote(gone.id, text: nil, deleted: true)),
             try AppDatabase.applyRemote(db, remote(kept.id, text: nil, deleted: true))]
        }
        #expect(removed == [true, false])
        #expect(try fetch(db, gone.id) == nil)
        #expect(try fetch(db, kept.id)?.text == "milk")
    }

    @Test func capturesFromElsewhereArriveWithTheirFiles() throws {
        let db = try AppDatabase(path: ":memory:")
        let id = newID(), att = newID()
        let photo = APIClient.RemoteCapture.Att(id: att, kind: "photo", mime: "image/jpeg", bytes: 3, duration_s: nil,
                                                blob_key: "sha256/ab/abc", present: true, caption: "a red mug",
                                                caption_model: "inkling-2-mini")
        try db.writer.write { try AppDatabase.applyRemote($0, remote(id, text: "from the mac", attachments: [photo])) }
        let c = try #require(try fetch(db, id))
        #expect(c.status == .done && !c.needsSync && c.captions == "a red mug")
        let a = try #require(try db.writer.read { try Attachment.fetchOne($0, key: att) })
        #expect(a.remoteKey == "sha256/ab/abc" && a.uploaded && a.localPath == "\(id)/\(att).jpg")
        #expect(a.captionModel == "inkling-2-mini")
        // Search finds it by its caption.
        #expect(try db.writer.read { try AppDatabase.search($0, "mug") }.map(\.id) == [id])
    }

    @Test func libraryPhotosArriveWithWhereTheyCameFrom() throws {
        let db = try AppDatabase(path: ":memory:")
        let id = newID(), att = newID()
        var photo = APIClient.RemoteCapture.Att(id: att, kind: "photo", mime: "image/heic", bytes: 3, duration_s: nil,
                                                blob_key: "sha256/ab/abc", present: true, caption: nil)
        photo.source = Attachment.librarySource
        photo.taken_at = "2026-11-19T09:30:00.000Z"
        photo.meta = JSONBlob(text: #"{"asset":{"width":4032},"image":{"{TIFF}":{"Model":"iPhone 18 Pro"}}}"#)
        try db.writer.write { try AppDatabase.applyRemote($0, remote(id, text: nil, attachments: [photo])) }
        let a = try #require(try db.writer.read { try Attachment.fetchOne($0, key: att) })
        #expect(a.source == "photos-library" && a.takenAt == parseISO("2026-11-19T09:30:00.000Z"))
        #expect(a.createdAt == a.takenAt) // photos sort by when they were taken
        #expect(a.localPath.hasSuffix(".heic") && !a.needsPreview) // the preview is the sender's job
        // The metadata goes back out as JSON, not as a quoted string.
        let c = try #require(try fetch(db, id))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(APIClient.CapturePayload(c, [a], device: "x"))) as! [String: Any]
        let sent = try #require((json["attachments"] as? [[String: Any]])?.first)
        #expect(((sent["meta"] as? [String: Any])?["asset"] as? [String: Any])?["width"] as? Int == 4032)
        #expect(sent["source"] as? String == "photos-library")
    }

    private func photo(_ db: AppDatabase, in captureID: String, caption: String? = nil) throws -> rlog.Attachment {
        let id = newID()
        let a = Attachment(id: id, captureId: captureID, kind: .photo, mime: "image/jpeg", bytes: 3,
                           localPath: "\(captureID)/\(id).jpg", uploaded: true, createdAt: Date(), caption: caption)
        try db.writer.write { try a.insert($0) }
        return a
    }

    private func remoteAtt(_ a: rlog.Attachment) -> APIClient.RemoteCapture.Att {
        .init(id: a.id, kind: "photo", mime: a.mime, bytes: 3, duration_s: nil, blob_key: "sha256/ab/\(a.id)", present: true, caption: a.caption)
    }

    @Test func deletingOnePhotoQueuesItAndKeepsTheRest() throws {
        let db = try AppDatabase(path: ":memory:")
        let c = try synced(db)
        let a = try photo(db, in: c.id, caption: "a fern"), b = try photo(db, in: c.id)
        try db.deleteAttachment(a.id)
        let (left, queued) = try db.writer.read { db in
            (try Attachment.fetchAll(db).map(\.id), try String.fetchAll(db, sql: "SELECT id FROM attachment_deletes"))
        }
        #expect(left == [b.id] && queued == [a.id])
        #expect(try fetch(db, c.id)?.captions == nil) // its caption is out of search

        // A pull that still lists it (the delete hasn't reached the hub) doesn't bring it back.
        try db.writer.write { try AppDatabase.applyRemote($0, remote(c.id, text: "milk", attachments: [remoteAtt(a), remoteAtt(b)])) }
        #expect(try db.writer.read { try Attachment.fetchCount($0) } == 1)
    }

    @Test func deletingTheOnlyThingInACaptureDeletesTheCapture() throws {
        let db = try AppDatabase(path: ":memory:")
        let c = try synced(db, text: "")
        let a = try photo(db, in: c.id)
        try db.deleteAttachment(a.id)
        #expect(try fetch(db, c.id)?.deletion == .everywhere)
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM attachment_deletes") } == 0)
    }

    @Test func aPhotoDeletedElsewhereGoesHereToo() throws {
        let db = try AppDatabase(path: ":memory:")
        let c = try synced(db)
        let a = try photo(db, in: c.id, caption: "a fern"), b = try photo(db, in: c.id)
        var r = remote(c.id, text: "milk", attachments: [remoteAtt(b)])
        r.deleted_attachments = [a.id]
        try db.writer.write { try AppDatabase.applyRemote($0, r) }
        #expect(try db.writer.read { try Attachment.fetchAll($0) }.map(\.id) == [b.id])
        #expect(try fetch(db, c.id)?.captions == nil)
    }

    @Test func pullPositionIsPerServer() throws {
        let db = try AppDatabase(path: ":memory:")
        let a = URL(string: "http://hub:8788")!, b = URL(string: "http://other")!
        try db.writer.write { try AppDatabase.setPulledSeq($0, server: a, 42) }
        #expect(try db.writer.read { try AppDatabase.pulledSeq($0, server: a) } == 42)
        #expect(try db.writer.read { try AppDatabase.pulledSeq($0, server: b) } == 0)
    }

    @Test func pushNamesItsBaseRevision() throws {
        let at = Date()
        let c = Capture(id: newID(), createdAt: at, updatedAt: at, status: .done, rev: "r1")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(APIClient.CapturePayload(c, [], device: "iphone-x"))) as! [String: Any]
        #expect(json["base_rev"] as? String == "r1")
        #expect(json["device"] as? String == "iphone-x")
    }

    // MARK: Tracks

    @Test func aTrackFromTheHubKeepsItsEndAndLength() throws {
        let db = try AppDatabase(path: ":memory:")
        var r = remote(newID(), text: "ridge loop")
        r.kind = Track.kind
        r.ended_at = "2026-11-05T11:30:00.000Z"
        r.distance_m = 5230.5
        try db.writer.write { try AppDatabase.applyRemote($0, r) }
        let track = try #require(try fetch(db, r.id))
        #expect(track.isTrack && !track.isRecordingTrack)
        #expect(track.distanceM == 5230.5)
        #expect(track.trackSummary == "TRACK · 3.25 MI · 2:30:00")

        // A hub from before tracks sends none of it: an edit from there doesn't unmake the track.
        try db.writer.write { try AppDatabase.applyRemote($0, remote(r.id, text: "ridge loop!", updated: "2026-11-05T12:00:00.000Z", rev: "r3")) }
        let after = try #require(try fetch(db, r.id))
        #expect(after.text == "ridge loop!")
        #expect(after.isTrack && after.distanceM == 5230.5)
    }

    @Test func aPushSendsTrackFieldsOnlyForATrack() throws {
        let at = Date()
        var c = Capture(id: newID(), createdAt: at, updatedAt: at, status: .done)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(APIClient.CapturePayload(c, []))) as! [String: Any]
        #expect(json["kind"] == nil && json["ended_at"] == nil)
        c.kind = Track.kind
        c.endedAt = at
        c.distanceM = 12
        json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(APIClient.CapturePayload(c, []))) as! [String: Any]
        #expect(json["kind"] as? String == "track")
        #expect(json["ended_at"] is String)
        #expect(json["distance_m"] as? Double == 12)
    }

    @Test func aTracksLengthIgnoresJitterAndPoorFixes() throws {
        let db = try AppDatabase(path: ":memory:")
        let id = newID(), t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // About 1.11 m of latitude a step: 100 steps north is 111 m.
        var points = (0...100).map { i in
            LocationPoint(id: newID(), ts: t0.addingTimeInterval(Double(i)), lat: 37 + Double(i) * 0.00001, lon: -122,
                          hAccuracy: 5, synced: false, trackId: id)
        }
        // Standing at the end: a metre of wander either way, and one wild fix.
        for i in 0..<60 {
            points.append(LocationPoint(id: newID(), ts: t0.addingTimeInterval(101 + Double(i)),
                                        lat: 37.001 + (i % 2 == 0 ? 0.00001 : -0.00001), lon: -122, hAccuracy: 5,
                                        synced: false, trackId: id))
        }
        points.append(LocationPoint(id: newID(), ts: t0.addingTimeInterval(200), lat: 37.01, lon: -122, hAccuracy: 400,
                                    synced: false, trackId: id))
        // A breadcrumb that isn't part of the track.
        points.append(LocationPoint(id: newID(), ts: t0.addingTimeInterval(300), lat: 38, lon: -122, hAccuracy: 5, synced: false))
        try db.writer.write { db in for p in points { try p.insert(db) } }

        let onTrack = try db.writer.read { try Track.points($0, id: id) }
        #expect(onTrack.count == 162)
        let meters = Track.meters(onTrack)
        #expect(meters > 105 && meters < 117)
    }
}

@MainActor
struct NotebookTests {
    let day = NoteTarget.today(parseISO("2026-12-13T01:00:00Z")!, zone: TimeZone(secondsFromGMT: -28800)!)

    @Test func offlineRelaunchAndSearch() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: newID())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "test.sqlite").path
        #expect(day.id == "8fa8ca90-4ed7-85fd-a4c7-3a77f8dac611")
        let t = Date(timeIntervalSince1970: 10000)
        do {
            let store = try AppDatabase(path: path)
            try store.addNote("ordinary moon")
            #expect(try store.saveNote(day, previous: nil, title: "", text: " \n") == nil)
            #expect(try store.writer.read { try AppDatabase.notes($0) }.isEmpty)
            let first = try store.saveNote(day, previous: nil, title: "Orbit", text: "moon", now: t)
            _ = try store.saveNote(.init(id: newID(), day: nil), previous: nil, title: "B", text: "stars", now: t + 1)
            _ = try store.saveNote(day, previous: first, title: "Orbit", text: "# moon 🌒", now: t + 2)
        }
        let reopened = try AppDatabase(path: path)
        try reopened.writer.read { db in
            let notes = try AppDatabase.notes(db)
            #expect(notes.count == 2)
            #expect(notes.first?.id == day.id)
            #expect(notes.first?.createdAt == t)
            #expect(notes.first?.needsSync == true)
            #expect(try AppDatabase.notes(db, byCreation: true).last?.id == day.id)
            #expect(try AppDatabase.notes(db, query: "orb moo").first?.text == "# moon 🌒")
            #expect(try AppDatabase.search(db, "moo").count == 1)
            #expect(try AppDatabase.recentSummaries(db).count == 1)
        }
    }

    @Test func tombstoneNeedsReceiptAndCannotEraseLaterTyping() throws {
        let store = try AppDatabase(path: ":memory:")
        let sent = try #require(try store.saveNote(day, previous: nil, title: "test", text: "mine"))
        let data = Data("""
            {"attachments":[],"note_received":true,"capture":{"id":"\(day.id)","kind":"note","deleted":true,
            "created_at":"2026-12-12T02:00:00Z","updated_at":"2026-12-12T02:00:00Z","rev":"gone","attachments":[]},
            "recovery":{"id":"\(newID())","kind":"note","title":"Recovery copy","text":"mine","deleted":false,
            "created_at":"2026-12-12T02:00:00Z","updated_at":"2026-12-12T02:00:00Z","rev":"copy","attachments":[]}}
            """.utf8)
        let reply = try JSONDecoder().decode(APIClient.CaptureResponse.self, from: data)
        let old = try JSONDecoder().decode(APIClient.CaptureResponse.self, from: Data(#"{"attachments":[]}"#.utf8))
        #expect(throws: URLError.self) {
            try store.writer.write { try AppDatabase.acceptNote($0, sent: sent, response: old) }
        }
        try store.writer.write { try AppDatabase.applyRemote($0, reply.capture!) }
        _ = try store.saveNote(day, previous: sent, title: "test", text: "still typing")
        for _ in 0..<2 {
            _ = try store.writer.write { try AppDatabase.acceptNote($0, sent: sent, response: reply) }
        }
        let notes = try store.writer.read { try AppDatabase.notes($0) }
        #expect(notes.count == 2)
        #expect(notes.contains { $0.text == "still typing" && $0.needsSync && $0.id == day.id })
        #expect(notes.contains { $0.text == "mine" && !$0.needsSync })
    }
}

extension NotebookTests {
    @Test func linksAndIndependentPhoto() throws {
        let store = try AppDatabase(path: ":memory:")
        let bytes = Data([1, 2, 3])
        let source = try #require(try store.addNote("photo", photos: [bytes]))
        let ref = "[[\(source.id.uppercased().prefix(8))]]"
        let links = try store.writer.read { try AppDatabase.noteLinks($0, text: ref) }
        let original = try #require(links.first?.attachments.first)
        let note = try #require(try store.saveNote(.init(id: newID(), day: nil), previous: nil, title: "Trips", text: ref, photo: original))
        defer { try? FileManager.default.removeItem(at: MediaStore.root.appending(path: note.id)) }
        try store.delete(source.id)
        try store.writer.read { db in
            let copy = try #require(try Attachment.filter(Attachment.Columns.captureId == note.id).fetchOne(db))
            #expect(copy.id != original.id)
            #expect(try Data(contentsOf: MediaStore.url(for: copy.localPath)) == bytes)
            #expect(try AppDatabase.noteLinks(db, text: ref).isEmpty)
            #expect(try AppDatabase.noteLinks(db, text: "[[Trips]]").first?.id == note.id)
        }
    }
}

#if NOTE_LOOPBACK
// Run against a fresh, disposable hub via server/test-notes.sh.
extension NotebookTests {
    @Test func twoOfflineDevicesAndLostReply() async throws {
        let a = try AppDatabase(path: ":memory:")
        let b = try AppDatabase(path: ":memory:")
        let api = APIClient(baseURL: URL(string: "http://127.0.0.1:18987")!, token: "dev")
        let target = day
        func write(_ db: AppDatabase, _ body: String) throws -> Capture {
            try #require(try db.saveNote(target, previous: nil, title: "Test", text: body))
        }
        let first = try write(a, "A")
        let second = try write(b, "B")
        let one = APIClient.CapturePayload(first, [], device: "a")
        let two = APIClient.CapturePayload(second, [], device: "b")
        _ = try await api.upsertCapture(one)
        _ = try await api.upsertCapture(two)
        let receipt = try await api.upsertCapture(two)
        _ = try await b.writer.write { try AppDatabase.acceptNote($0, sent: second, response: receipt) }
        let page = try await api.changes(since: 0)
        #expect(page.changes.count == 2)
        let rows = try await b.writer.read { try AppDatabase.notes($0) }
        #expect(rows.compactMap(\.text).sorted() == ["A", "B"])
        #expect(rows.allSatisfy { !$0.needsSync })
        #expect(rows.filter { $0.dailyDate != nil }.count == 1)
        let current = try #require(rows.first { $0.id == target.id })
        let edit = try #require(try b.saveNote(target, previous: current, title: "Test", text: "offline"))
        try await api.deleteCapture(target.id)
        let stale = APIClient.CapturePayload(edit, [], device: "b")
        let deleted = try await api.upsertCapture(stale)
        #expect(deleted.recovery?.text == edit.text)
        let removed = try await b.writer.write { try AppDatabase.acceptNote($0, sent: edit, response: deleted) }
        #expect(removed)
        let recovered = try await b.writer.read { try AppDatabase.notes($0) }
        #expect(recovered.count == 2)
        #expect(recovered.contains { $0.text == "offline" && !$0.needsSync })
    }
}
#endif

extension NotebookTests {
    @Test func dailyHeadingAndSyncMarkFollowTheNote() throws {
        let store = try AppDatabase(path: ":memory:")
        var note = try #require(try store.saveNote(day, previous: nil, title: "Legacy title", text: "Body"))
        #expect(note.noteName == day.day)
        #expect(note.title == "Legacy title")
        typealias Mark = SyncIndicator.State
        var status = SyncEngine.Status()
        #expect(Mark.note(nil, photos: [], status: status) == .draft)
        #expect(Mark.note(note, photos: [], status: status) == .pending(nil))
        status.phase = .downloading(attachmentID: "photo")
        #expect(Mark(status: status) == .downloading)
        #expect(Mark.note(note, photos: [], status: status) == .pending(nil))
        status.phase = .sending(captureID: "another")
        #expect(Mark(status: status) == .sending)
        #expect(Mark.note(note, photos: [], status: status) == .pending(nil))
        status.phase = .sending(captureID: note.id)
        #expect(Mark.note(note, photos: [], status: status) == .sending)
        status.phase = .idle
        status.lastError = "Offline"
        #expect(Mark.note(note, photos: [], status: status) == .error)
        note.syncedUpdatedAt = note.updatedAt
        #expect(Mark.note(note, photos: [], status: status) == .synced)
        note.dailyDate = nil
        #expect(note.noteName == "Legacy title")
    }
}

@MainActor
struct WritingTests {
    @Test func cycleTaskPreservesIndentAndCaret() {
        var text = "🍎\n  call 🎵\nnext"
        var selection = NSRange(location: "🍎\n  call 🎵".utf16.count, length: 0)
        for marker in ["- [ ] ", "- [x] ", ""] {
            let edit = TaskEdit(text, selection: selection)
            text = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
            selection = edit.selection
            #expect(text == "🍎\n  \(marker)call 🎵\nnext")
            #expect(selection.location == "🍎\n  \(marker)call 🎵".utf16.count)
        }
    }

    @Test func taskOnEmptyLineOrBullet() {
        for (source, expected) in [("", "- [ ] "), ("abc\n", "abc\n- [ ] "), ("- milk", "- [ ] milk"),
                                   ("* [X] coffee", "coffee"), ("- [ ]", "- [x] ")] {
            let edit = TaskEdit(source, selection: NSRange(location: source.utf16.count, length: 0))
            #expect((source as NSString).replacingCharacters(in: edit.range, with: edit.replacement) == expected)
            #expect(edit.selection.location == expected.utf16.count)
        }
    }

    @Test func taskCyclesEachSelectedLineOnItsOwn() {
        let source = "intro\nmilk\n\t- eggs\n\n* [ ] tea\n- [x] done\nafter"
        let from = ("intro\nmi" as NSString).length
        let to = ("intro\nmilk\n\t- eggs\n\n* [ ] tea\n- [x] do" as NSString).length
        let edit = TaskEdit(source, selection: NSRange(location: from, length: to - from))
        let result = (source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect(result == "intro\n- [ ] milk\n\t- [ ] eggs\n\n* [x] tea\ndone\nafter")
        // The selection still runs from "lk" to "do".
        #expect((result as NSString).substring(with: edit.selection) == "lk\n\t- [ ] eggs\n\n* [x] tea\ndo")

        // A selection that ends at the start of a line leaves that line alone.
        let whole = TaskEdit("a\nb\nc", selection: NSRange(location: 0, length: 4))
        #expect(("a\nb\nc" as NSString).replacingCharacters(in: whole.range, with: whole.replacement) == "- [ ] a\n- [ ] b\nc")
        #expect(whole.selection == NSRange(location: 0, length: 16))
    }

    @Test func activityKeepsOutstandingRequestsSeparateFromBoundedHistory() {
        let log = SyncActivity()
        let id = log.begin("Upload")
        for n in 0...100 { log.record("Event \(n)") }
        #expect(log.recent.count == 100)
        #expect(log.recent.first?.name == "Event 100")
        #expect(log.active.first?.id == id)
        log.finish(id, "HTTP 503", failed: true)
        #expect(log.active.isEmpty)
        #expect(log.recent.first?.failed == true)
        #expect(log.recent.first?.end != nil)
        #expect(log.recent.count == 100)
    }
}
