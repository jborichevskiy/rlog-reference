import Foundation
import GRDB

/// Local SQLite (GRDB). Mirrors the server schema plus local-only sync state.
/// File: Application Support/capture.sqlite — inspect it with any SQLite tool.
nonisolated final class AppDatabase: Sendable {
    let writer: DatabaseQueue

    static let shared: AppDatabase = {
        do {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                return try AppDatabase(path: ":memory:")
            }
            let dir = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            return try AppDatabase(path: dir.appending(path: "capture.sqlite").path)
        } catch {
            fatalError("Could not open database: \(error)")
        }
    }()

    init(path: String) throws {
        writer = try DatabaseQueue(path: path)
        try Self.migrator.migrate(writer)
    }

    private static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.create(table: "captures") { t in
                t.primaryKey("id", .text)
                t.column("created_at", .datetime).notNull().indexed()
                t.column("updated_at", .datetime).notNull()
                t.column("lat", .double)
                t.column("lon", .double)
                t.column("h_accuracy", .double)
                t.column("altitude", .double)
                t.column("text", .text)
                t.column("transcript", .text)
                t.column("status", .text).notNull()
                t.column("synced_updated_at", .datetime)
            }
            try db.create(table: "attachments") { t in
                t.primaryKey("id", .text)
                t.column("capture_id", .text).notNull().indexed()
                    .references("captures", onDelete: .cascade)
                t.column("kind", .text).notNull()
                t.column("mime", .text).notNull()
                t.column("bytes", .integer)
                t.column("duration_s", .double)
                t.column("local_path", .text).notNull()
                t.column("uploaded", .boolean).notNull().defaults(to: false)
                t.column("created_at", .datetime).notNull()
            }
            try db.create(table: "locations") { t in
                t.primaryKey("id", .text)
                t.column("ts", .datetime).notNull().indexed()
                t.column("lat", .double).notNull()
                t.column("lon", .double).notNull()
                t.column("h_accuracy", .double)
                t.column("altitude", .double)
                t.column("speed", .double)
                t.column("course", .double)
                t.column("synced", .boolean).notNull().defaults(to: false).indexed()
            }
        }
        m.registerMigration("v2-deletes") { db in
            try db.alter(table: "captures") { t in
                t.add(column: "deletion", .text)
                t.add(column: "remote_deleted_at", .datetime)
            }
        }
        m.registerMigration("v3-archive") { db in
            try db.alter(table: "captures") { t in t.add(column: "archived_at", .datetime) }
        }
        // Full-text index over note and transcript. GRDB keeps it in step with `captures`
        // through triggers, and fills it from the rows already there.
        m.registerMigration("v4-search") { db in
            try db.create(virtualTable: "captures_ft", using: FTS5()) { t in
                t.synchronize(withTable: "captures")
                t.column("text")
                t.column("transcript")
            }
        }
        // Photo captions, and the search index rebuilt to cover them.
        m.registerMigration("v5-captions") { db in
            try db.alter(table: "attachments") { t in t.add(column: "caption", .text) }
            try db.alter(table: "captures") { t in t.add(column: "captions", .text) }
            try db.drop(table: "captures_ft")
            try db.dropFTS5SynchronizationTriggers(forTable: "captures_ft")
            try db.create(virtualTable: "captures_ft", using: FTS5()) { t in
                t.synchronize(withTable: "captures")
                t.column("text")
                t.column("transcript")
                t.column("captions")
            }
        }
        // Sync v2: the hub revision each capture is based on, where the hub keeps each
        // file, and how far this phone has pulled.
        m.registerMigration("v6-sync") { db in
            try db.alter(table: "captures") { t in t.add(column: "rev", .text) }
            try db.alter(table: "attachments") { t in t.add(column: "remote_key", .text) }
            try db.create(table: "sync_state") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }
        // Photos brought in from the photo library: where each came from, when it was taken
        // and its own metadata; which photo-library assets have been seen (so one deleted
        // here isn't brought in again); and single photos waiting to be deleted on the hub.
        m.registerMigration("v7-library") { db in
            try db.alter(table: "attachments") { t in
                t.add(column: "source", .text)
                t.add(column: "taken_at", .datetime)
                t.add(column: "meta", .text)
                t.add(column: "preview_uploaded", .boolean).notNull().defaults(to: true)
            }
            try db.create(table: "photo_imports") { t in
                t.primaryKey("asset_id", .text)
                // `pending` until looked at; then `done` (brought in, or saved from rlog's
                // own camera) or `skipped` (a video, a screenshot when those are off, gone).
                t.column("state", .text).notNull()
                t.column("capture_id", .text)
                t.column("attachment_id", .text)
                t.column("at", .datetime).notNull()
            }
            try db.create(table: "attachment_deletes") { t in
                t.primaryKey("id", .text)
                t.column("capture_id", .text).notNull()
            }
        }
        // Which model wrote each caption.
        m.registerMigration("v8-caption-model") { db in
            try db.alter(table: "attachments") { t in t.add(column: "caption_model", .text) }
        }
        // Tracks: a capture of kind "track" is an enhanced-location recording, and the
        // breadcrumbs taken during it carry its id.
        m.registerMigration("v9-tracks") { db in
            try db.alter(table: "captures") { t in
                t.add(column: "kind", .text)
                t.add(column: "ended_at", .datetime)
                t.add(column: "distance_m", .double)
            }
            try db.alter(table: "locations") { t in t.add(column: "track_id", .text) }
            try db.create(index: "locations_track", on: "locations", columns: ["track_id", "ts"])
        }
        // Local only: when this device wrote each caption, so the Mac can show the latest.
        m.registerMigration("v10-captioned-at") { db in
            try db.alter(table: "attachments") { t in t.add(column: "captioned_at", .datetime) }
        }
        m.registerMigration("v11-notes") { db in
            try db.alter(table: "captures") { t in
                t.add(column: "title", .text)
                t.add(column: "daily_date", .text)
            }
            try db.execute(sql: "CREATE UNIQUE INDEX daily_notes ON captures(daily_date) WHERE daily_date IS NOT NULL")
            try db.drop(table: "captures_ft")
            try db.dropFTS5SynchronizationTriggers(forTable: "captures_ft")
            try db.create(virtualTable: "captures_ft", using: FTS5()) { t in
                t.synchronize(withTable: "captures")
                t.column("text")
                t.column("title")
                t.column("transcript")
                t.column("captions")
            }
        }
        // Daily dates are the visible titles of daily notes.
        m.registerMigration("v12-search-daily-date") { db in
            try db.drop(table: "captures_ft")
            try db.dropFTS5SynchronizationTriggers(forTable: "captures_ft")
            try db.create(virtualTable: "captures_ft", using: FTS5()) { t in
                t.synchronize(withTable: "captures")
                for column in ["text", "title", "daily_date", "transcript", "captions"] { t.column(column) }
            }
        }
        return m
    }
}

// MARK: - Queries used by the UI and sync

nonisolated extension AppDatabase {
    static func recentSummaries(_ db: Database, archived: Bool = false, limit: Int = 100) throws -> [CaptureSummary] {
        try Capture
            .filter(sql: "kind IS NOT 'note'")
            .filter(Capture.Columns.deletion == nil || Capture.Columns.deletion != Capture.Deletion.everywhere.rawValue)
            .filter(archived ? Capture.Columns.archivedAt != nil : Capture.Columns.archivedAt == nil)
            .including(all: Capture.attachments.order(Attachment.Columns.createdAt))
            .order(Capture.Columns.createdAt.desc)
            .limit(limit)
            .asRequest(of: CaptureSummary.self)
            .fetchAll(db)
    }

    /// Mobile Search includes notes. The Mac Captures pane keeps its own scope.
    static func search(_ db: Database, _ query: String, includeNotes: Bool = false, limit: Int = 200) throws -> [CaptureSummary] {
        guard let pattern = prefixPattern(query) else { return [] }
        var request = Capture.filter(sql: "rowid IN (SELECT rowid FROM captures_ft WHERE captures_ft MATCH ?)",
                                     arguments: [pattern])
        if !includeNotes { request = request.filter(sql: "kind IS NOT 'note'") }
        return try request
            .filter(Capture.Columns.deletion == nil || Capture.Columns.deletion != Capture.Deletion.everywhere.rawValue)
            .filter(Capture.Columns.archivedAt == nil)
            .including(all: Capture.attachments.order(Attachment.Columns.createdAt))
            .order(Capture.Columns.createdAt.desc)
            .limit(limit)
            .asRequest(of: CaptureSummary.self)
            .fetchAll(db)
    }

    /// The notes and captures whose ids start with these prefixes (the agent's `[[3f2a9c1e]]` refs).
    /// Tombstones are left out; archived ones are kept, since the agent sees those too.
    static func captures(_ db: Database, idPrefixes: [String]) throws -> [CaptureSummary] {
        let prefixes = idPrefixes.filter { $0.count >= AgentAnswer.prefixLength }
        guard !prefixes.isEmpty else { return [] }
        return try Capture
            .filter(sql: "substr(id, 1, \(AgentAnswer.prefixLength)) IN (\(prefixes.map { _ in "?" }.joined(separator: ",")))",
                    arguments: StatementArguments(prefixes))
            .filter(Capture.Columns.deletion == nil || Capture.Columns.deletion != Capture.Deletion.everywhere.rawValue)
            .including(all: Capture.attachments.order(Attachment.Columns.createdAt))
            .asRequest(of: CaptureSummary.self)
            .fetchAll(db)
    }

    /// Mutates a capture and bumps `updatedAt` so it re-syncs.
    func updateCapture(_ id: String, _ change: @Sendable (inout Capture) -> Void) throws {
        try writer.write { db in
            guard var c = try Capture.fetchOne(db, key: id) else { return }
            change(&c)
            c.updatedAt = Date()
            try c.update(db)
        }
    }

    /// Stores a photo's caption, folds it into the capture's `captions` for search, and
    /// queues the capture to post again so the server gets it. `updatedAt` stays as is:
    /// that's for the user's edits. `model` is the model that wrote it.
    func setCaption(_ attachmentId: String, _ caption: String, model: String? = nil, at: Date = Date()) throws {
        try writer.write { db in
            guard let att = try Attachment.fetchOne(db, key: attachmentId) else { return }
            try db.execute(sql: "UPDATE attachments SET caption = ?, caption_model = ?, captioned_at = ? WHERE id = ?",
                           arguments: [caption, model, at, att.id])
            try db.execute(sql: """
                UPDATE captures SET synced_updated_at = NULL,
                  captions = (SELECT group_concat(caption, char(10)) FROM attachments
                              WHERE capture_id = ?1 AND caption IS NOT NULL)
                WHERE id = ?1
                """, arguments: [att.captureId])
        }
    }

    /// How many photos there are and how many have a caption.
    static func photoCaptionCounts(_ db: Database) throws -> (described: Int, total: Int) {
        let row = try Row.fetchOne(db, sql: """
            SELECT COUNT(a.caption) AS described, COUNT(*) AS total
            FROM attachments a JOIN captures c ON c.id = a.capture_id
            WHERE \(livePhotos)
            """)
        return (row?["described"] ?? 0, row?["total"] ?? 0)
    }

    /// Photos with no caption yet, newest first: what the Mac's local model has left to do.
    static func undescribedPhotos(_ db: Database, limit: Int = -1) throws -> [Attachment] {
        try Attachment.fetchAll(db, sql: """
            SELECT a.* FROM attachments a JOIN captures c ON c.id = a.capture_id
            WHERE \(livePhotos) AND a.caption IS NULL
            ORDER BY a.created_at DESC LIMIT ?
            """, arguments: [limit])
    }

    /// The photos captioned most recently on this device, latest first. Captions from
    /// before `captioned_at`, or from another device, come after, newest photo first.
    static func recentlyDescribedPhotos(_ db: Database, limit: Int) throws -> [Attachment] {
        try Attachment.fetchAll(db, sql: """
            SELECT a.* FROM attachments a JOIN captures c ON c.id = a.capture_id
            WHERE \(livePhotos) AND a.caption IS NOT NULL
            ORDER BY a.captioned_at DESC, a.created_at DESC LIMIT ?
            """, arguments: [limit])
    }

    private static let livePhotos = "c.kind IS NOT 'note' AND a.kind = 'photo' AND c.status = 'done' AND c.deletion IS NULL"

    /// Deletes a capture here and, through the next sync, on the hub and every other device.
    /// The server delete is queued in the row (works offline); the row never uploads again.
    func delete(_ captureID: String) throws {
        try writer.write { db in
            guard let c = try Capture.fetchOne(db, key: captureID) else { return }
            if c.remoteDeletedAt != nil {
                // Already off the server (an older "delete from server").
                _ = try Capture.deleteOne(db, key: captureID)
            } else {
                // Tombstone: content gone now, row kept until the server confirms.
                try Attachment.filter(Attachment.Columns.captureId == captureID).deleteAll(db)
                try db.execute(sql: """
                    UPDATE captures SET deletion = ?, text = NULL, transcript = NULL,
                      lat = NULL, lon = NULL, h_accuracy = NULL, altitude = NULL WHERE id = ?
                    """, arguments: [Capture.Deletion.everywhere.rawValue, captureID])
            }
        }
        try? FileManager.default.removeItem(at: MediaStore.root.appending(path: captureID))
    }

    /// Removes one photo from a capture, here and (through the next sync) on the hub and
    /// every other device. A capture left with nothing in it goes too.
    func deleteAttachment(_ attachmentID: String) throws {
        let (path, emptied): (String?, String?) = try writer.write { db in
            guard let att = try Attachment.fetchOne(db, key: attachmentID),
                  let c = try Capture.fetchOne(db, key: att.captureId) else { return (nil, nil) }
            let others = try Attachment.filter(Attachment.Columns.captureId == c.id).fetchCount(db) - 1
            if others == 0 && (c.text ?? "").isEmpty && (c.transcript ?? "").isEmpty && c.status == .done {
                return (nil, c.id)
            }
            _ = try att.delete(db)
            // A local-only capture isn't on the hub any more; nothing to tell it.
            if c.deletion == nil {
                try db.execute(sql: "INSERT OR IGNORE INTO attachment_deletes (id, capture_id) VALUES (?, ?)",
                               arguments: [att.id, c.id])
            }
            try Self.refreshCaptions(db, captureID: c.id)
            return (att.localPath, nil)
        }
        if let emptied { try delete(emptied) }
        if let path { try? FileManager.default.removeItem(at: MediaStore.url(for: path)) }
    }

    /// Folds a capture's photo captions into `captions`, which search reads.
    static func refreshCaptions(_ db: Database, captureID: String) throws {
        try db.execute(sql: """
            UPDATE captures SET captions = (SELECT group_concat(caption, char(10)) FROM attachments
                                            WHERE capture_id = ?1 AND caption IS NOT NULL)
            WHERE id = ?1
            """, arguments: [captureID])
    }

    /// Hides a capture from the list without deleting it. Syncs like any other edit.
    func setArchived(_ captureID: String, _ archived: Bool) throws {
        try updateCapture(captureID) { $0.archivedAt = archived ? Date() : nil }
    }

    /// A finished capture typed on this device: a note and any photos (JPEG data), ready
    /// to sync. Nil if there's nothing in it.
    @discardableResult
    func addNote(_ text: String, photos: [Data] = [], at date: Date = Date()) throws -> Capture? {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty || !photos.isEmpty else { return nil }
        let capture = Capture(id: newID(), createdAt: date, updatedAt: date, text: note.isEmpty ? nil : note, status: .done)
        var atts: [Attachment] = []
        for data in photos {
            let id = newID()
            let path = MediaStore.relativePath(captureId: capture.id, attachmentId: id, ext: "jpg")
            try data.write(to: try MediaStore.prepare(path), options: .atomic)
            atts.append(Attachment(id: id, captureId: capture.id, kind: .photo, mime: "image/jpeg", bytes: data.count,
                                   localPath: path, uploaded: false, createdAt: date))
        }
        try writer.write { db in
            try capture.insert(db)
            for a in atts { try a.insert(db) }
        }
        return capture
    }

    /// Captures left `recording`/`open` by a crash or kill become `done` so they sync.
    func finalizeAbandoned(except activeID: String?) throws {
        try writer.write { db in
            var stale = try Capture.filter(Capture.Columns.status != Capture.Status.done.rawValue).fetchAll(db)
            stale.removeAll { $0.id == activeID }
            for var c in stale {
                c.status = .done
                c.updatedAt = Date()
                try c.update(db)
            }
        }
    }
}
