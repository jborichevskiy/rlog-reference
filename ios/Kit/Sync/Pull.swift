import Foundation
import GRDB

/// Applying what the hub has to the local copy: the reply to a push, and the change feed.
nonisolated extension AppDatabase {
    /// Puts the hub's version of a capture in place, with its attachments.
    ///
    /// A capture with edits not yet pushed keeps them: the next push sends them with the
    /// revision they started from, the hub merges, and the merged result comes back.
    /// `pushed` is the `updatedAt` a push just sent; if the capture still has it, nothing
    /// was edited while the push was in flight and the reply can replace it.
    ///
    /// Returns true if the capture was removed (its media folder should go too).
    @discardableResult
    static func applyRemote(_ db: Database, _ r: APIClient.RemoteCapture, pushed: Date? = nil) throws -> Bool {
        let local = try Capture.fetchOne(db, key: r.id)

        if local?.kind == "note" {
            guard r.kind == "note" else { return false }
            if let local, local.needsSync && local.updatedAt != pushed { return false }
        }
        if r.deleted {
            guard let local else { return false }
            // Deleted from the server on purpose, kept here as local-only.
            if local.deletion == .remote { return false }
            _ = try Capture.deleteOne(db, key: r.id) // attachments go with it
            return true
        }

        if let local {
            if local.deletion != nil || local.status != .done { return false }
            if local.needsSync && local.updatedAt != pushed { return false }
        }
        guard let created = parseISO(r.created_at), let updated = parseISO(r.updated_at) else { return false }

        var c = local ?? Capture(id: r.id, createdAt: created, updatedAt: updated, status: .done)
        c.updatedAt = updated
        c.syncedUpdatedAt = updated
        c.lat = r.lat; c.lon = r.lon; c.hAccuracy = r.h_accuracy; c.altitude = r.altitude
        c.text = r.text; c.transcript = r.transcript
        c.archivedAt = r.archived_at.flatMap(parseISO)
        // A hub from before tracks sends none of these: keep what's here.
        if let kind = r.kind {
            c.kind = kind
            if kind == "note" {
                c.createdAt = created
                c.title = r.title
                c.dailyDate = r.daily_date
            }
            c.endedAt = r.ended_at.flatMap(parseISO)
            c.distanceM = r.distance_m
        }
        c.rev = r.rev
        try c.save(db)

        // Photos deleted here whose delete hasn't reached the hub yet: don't take them back.
        let leaving = try Set(String.fetchAll(
            db, sql: "SELECT id FROM attachment_deletes WHERE capture_id = ?", arguments: [r.id]))
        for a in r.attachments where !leaving.contains(a.id) {
            let taken = a.taken_at.flatMap(parseISO)
            if var mine = try Attachment.fetchOne(db, key: a.id) {
                guard mine.captureId == r.id else { continue }
                if a.present { mine.remoteKey = a.blob_key; mine.uploaded = true }
                if let caption = a.caption {
                    // A hub from before it kept models sends none: keep ours for our own caption.
                    if caption != mine.caption || a.caption_model != nil { mine.captionModel = a.caption_model }
                    mine.caption = caption
                }
                if a.preview_key != nil { mine.previewUploaded = true }
                mine.source = mine.source ?? a.source
                mine.takenAt = mine.takenAt ?? taken
                mine.meta = mine.meta ?? a.meta?.text
                try mine.update(db)
            } else {
                guard let kind = Attachment.Kind(rawValue: a.kind) else { continue }
                // From another device: the file arrives later, from `remoteKey`.
                try Attachment(
                    id: a.id, captureId: r.id, kind: kind, mime: a.mime, bytes: a.bytes, durationS: a.duration_s,
                    localPath: MediaStore.relativePath(captureId: r.id, attachmentId: a.id, ext: Self.ext(a.mime)),
                    uploaded: true, createdAt: taken ?? created, caption: a.caption,
                    captionModel: a.caption_model,
                    remoteKey: a.present ? a.blob_key : nil,
                    source: a.source, takenAt: taken, meta: a.meta?.text
                ).insert(db)
            }
        }
        // Photos another device removed from this capture.
        for id in r.deleted_attachments ?? [] {
            guard let gone = try Attachment.fetchOne(db, key: id), gone.captureId == r.id else { continue }
            _ = try gone.delete(db)
            try? FileManager.default.removeItem(at: MediaStore.url(for: gone.localPath))
        }
        try refreshCaptions(db, captureID: r.id)
        return false
    }

    /// How far this phone has read the hub's change feed. Kept per server, since each
    /// hub counts on its own.
    static func pulledSeq(_ db: Database, server: URL) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = ?",
                         arguments: ["pulled-with-notes:" + server.absoluteString]) ?? 0
    }

    static func setPulledSeq(_ db: Database, server: URL, _ seq: Int) throws {
        try db.execute(sql: """
            INSERT INTO sync_state (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """, arguments: ["pulled-with-notes:" + server.absoluteString, String(seq)])
    }

    private static func ext(_ mime: String) -> String {
        switch mime {
        case "image/jpeg": "jpg"
        case "image/heic": "heic"
        case "image/png": "png"
        case "image/gif": "gif"
        case "video/mp4": "mp4"
        case "video/webm": "webm"
        default: "m4a"
        }
    }
}

nonisolated func parseISO(_ s: String) -> Date? {
    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(s))
        ?? (try? Date.ISO8601FormatStyle().parse(s))
}
