import CryptoKit
import Foundation
import GRDB

nonisolated struct NoteTarget: Hashable, Sendable, Codable {
    let id: String
    let day: String?

    static func localDay(_ date: Date, zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    static func today(_ date: Date = Date(), zone: TimeZone = .current) -> Self {
        daily(localDay(date, zone: zone))
    }

    /// The daily note of a "YYYY-MM-DD" day.
    static func daily(_ day: String) -> Self {
        // Same namespaced UUIDv8 as dailyID in server/app.ts.
        var bytes = Array(SHA256.hash(data: Data(("rlog.daily.v1/" + day).utf8)).prefix(16))
        bytes[6] = 0x80 | (bytes[6] & 15)
        bytes[8] = 0x80 | (bytes[8] & 63)
        let uuid = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return Self(id: uuid.uuidString.lowercased(), day: day)
    }
}

nonisolated extension Capture {
    var noteTarget: NoteTarget? {
        kind == "note" ? NoteTarget(id: id, day: dailyDate) : nil
    }

    var noteName: String {
        if let dailyDate { return dailyDate }
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
        return text?.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Untitled"
    }
}

nonisolated extension AppDatabase {
    static func prefixPattern(_ query: String) -> FTS5Pattern? {
        FTS5Pattern(matchingAllPrefixesIn: query)
    }

    static func notes(_ db: Database, query: String = "", byCreation: Bool = false) throws -> [Capture] {
        var request = Capture.filter(Column("kind") == "note" && Capture.Columns.deletion == nil)
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let pattern = prefixPattern(query) else { return [] }
            request = request.filter(sql: "rowid IN (SELECT rowid FROM captures_ft WHERE captures_ft MATCH ?)",
                                     arguments: ["{title text daily_date} : (\(pattern.rawPattern))"])
        }
        return try request.order((byCreation ? Capture.Columns.createdAt : Capture.Columns.updatedAt).desc,
                                 Column("id")).fetchAll(db)
    }

    /// Each keystroke commits locally. Compare the editor's snapshot inside the write
    /// transaction so a pull (or another window) can't silently replace its base.
    func saveNote(_ target: NoteTarget, previous: Capture?, title: String, text: String,
                  photo: Attachment? = nil, now: Date = Date()) throws -> Capture? {
        try writer.write { db in
            let current = try Capture.fetchOne(db, key: target.id)
            if previous == nil && photo == nil && (title + text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
            guard current == nil || current?.kind == "note" else { throw CocoaError(.fileWriteUnknown) }
            let stale = current?.text != previous?.text || current?.title != previous?.title || (current == nil && previous != nil)
            var note = current ?? Capture(id: target.id, createdAt: now, updatedAt: now, status: .done,
                                          kind: "note", dailyDate: target.day)
            if stale {
                note = Capture(id: newID(), createdAt: now, updatedAt: now, status: .done, kind: "note")
            }
            note.title = stale ? "Recovery copy · " + (title.isEmpty ? target.day ?? "Untitled" : title) : title
            note.text = text
            note.updatedAt = max(now, (current?.updatedAt ?? .distantPast).addingTimeInterval(0.002))
            note.syncedUpdatedAt = nil
            // An existing note writes only the columns that changed. Observations are rerun for
            // the columns a statement names, so writing every column on each keystroke reran
            // them all, the map's whole track included.
            func write() throws {
                if let current, !stale { try note.updateChanges(db, from: current) } else { try note.save(db) }
            }
            if let photo {
                let attachment = try Self.copyPhoto(photo, into: note.id)
                note.text = text + "\n![Photo](attachment:\(attachment.id))\n"
                try write()
                try attachment.insert(db)
            } else {
                try write()
            }
            // Return the exact SQLite timestamp used to compare in-flight receipts.
            return try Capture.fetchOne(db, key: note.id)
        }
    }

    /// Stores a picture put straight into a note (pasted, dropped or picked) as the note's
    /// own attachment. It never becomes a capture. The note's text already embeds `id`.
    func addNotePhoto(_ photo: IncomingPhoto, id: String, to noteID: String, now: Date = Date()) throws {
        let path = MediaStore.relativePath(captureId: noteID, attachmentId: id, ext: photo.ext)
        try photo.data.write(to: try MediaStore.prepare(path), options: .atomic)
        var attachment = Attachment(id: id, captureId: noteID, kind: .photo, mime: photo.mime, bytes: photo.data.count,
                                    localPath: path, uploaded: false, createdAt: now)
        attachment.previewUploaded = !Attachment.wantsPreview(photo.mime)
        try writer.write { db in
            guard var note = try Capture.fetchOne(db, key: noteID), note.kind == "note" else { throw CocoaError(.fileWriteUnknown) }
            try attachment.insert(db)
            // The note goes up again with the new attachment in its list.
            note.updatedAt = max(now, note.updatedAt.addingTimeInterval(0.002))
            note.syncedUpdatedAt = nil
            try note.update(db)
        }
    }

    /// Removes the note's photos that its text no longer embeds, here and (through the
    /// next sync) everywhere. Only once the note is synced: until then another device's
    /// photo can be here before the text that embeds it.
    func pruneNotePhotos(_ noteID: String) throws {
        let paths: [String] = try writer.write { db in
            guard let note = try Capture.fetchOne(db, key: noteID), note.kind == "note",
                  note.deletion == nil, !note.needsSync else { return [] }
            let used = NoteEmbed.ids(in: note.text ?? "")
            var gone: [String] = []
            for photo in try Attachment.filter(Attachment.Columns.captureId == noteID).fetchAll(db)
                where photo.kind == .photo && !used.contains(photo.id.lowercased()) {
                _ = try photo.delete(db)
                try db.execute(sql: "INSERT OR IGNORE INTO attachment_deletes (id, capture_id) VALUES (?, ?)",
                               arguments: [photo.id, noteID])
                gone.append(photo.localPath)
            }
            return gone
        }
        for path in paths { try? FileManager.default.removeItem(at: MediaStore.url(for: path)) }
    }

    // A local file needs its own lifetime too. The hub deduplicates by SHA.
    private static func copyPhoto(_ photo: Attachment, into id: String) throws -> Attachment {
        guard photo.kind == .photo else { throw CocoaError(.fileReadUnsupportedScheme) }
        let source = MediaStore.url(for: photo.localPath)
        var copy = photo
        copy.id = newID()
        copy.captureId = id
        copy.localPath = MediaStore.relativePath(captureId: id, attachmentId: copy.id, ext: source.pathExtension)
        copy.uploaded = false
        copy.remoteKey = nil
        copy.previewUploaded = !Attachment.wantsPreview(copy.mime)
        copy.source = nil
        try FileManager.default.copyItem(at: source, to: MediaStore.prepare(copy.localPath))
        return copy
    }

    static func acceptNote(_ db: Database, sent: Capture, response: APIClient.CaptureResponse) throws -> Bool {
        guard response.note_received == true, let head = response.capture, head.kind == "note",
              head.id == sent.id, head.rev != nil else { throw URLError(.badServerResponse) }
        if head.deleted {
            guard let copy = response.recovery, !copy.deleted, copy.kind == "note",
                  copy.id != sent.id, copy.text == sent.text, copy.daily_date == nil,
                  copy.rev != nil else { throw URLError(.badServerResponse) }
        }
        if let copy = response.recovery {
            try applyRemote(db, copy)
            guard try Capture.fetchOne(db, key: copy.id) != nil else { throw URLError(.badServerResponse) }
        }
        if var current = try Capture.fetchOne(db, key: sent.id), current.updatedAt != sent.updatedAt {
            // Continue typing against our accepted revision without overwriting newer typing.
            if !head.deleted && head.text == sent.text && head.title == sent.title {
                current.rev = head.rev
                try current.update(db)
            }
            return false
        }
        if head.deleted, let id = response.recovery?.id, var recovery = try Capture.fetchOne(db, key: id) {
            // Keep locally available embeds when the original media folder is removed.
            for photo in try Attachment.filter(Attachment.Columns.captureId == sent.id).fetchAll(db)
                where photo.kind == .photo && MediaStore.size(of: photo.localPath) != nil {
                let copy = try copyPhoto(photo, into: id)
                try copy.insert(db)
                recovery.text = recovery.text?.replacingOccurrences(of: "attachment:" + photo.id,
                                                                    with: "attachment:" + copy.id)
                recovery.syncedUpdatedAt = nil
                try recovery.update(db)
            }
        }
        return try applyRemote(db, head, pushed: sent.updatedAt)
    }
}

nonisolated extension AppDatabase {
    /// Names to offer while a `[[link]]` is being typed: notes whose title or daily date
    /// contains `query`, those that start with it first, then the most recently edited.
    /// With nothing typed yet, the most recently edited notes.
    static func noteNames(_ db: Database, matching query: String, excluding id: String, limit: Int = 8) throws -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let escaped = q.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let names = try String.fetchAll(db, sql: """
            SELECT name FROM (
              SELECT COALESCE(daily_date, NULLIF(TRIM(title), '')) AS name, updated_at
              FROM captures WHERE kind = 'note' AND deletion IS NULL AND id != ?
            )
            WHERE name IS NOT NULL AND name LIKE ? ESCAPE '\\'
            ORDER BY name LIKE ? ESCAPE '\\' DESC, updated_at DESC
            LIMIT ?
            """, arguments: [id, "%" + escaped + "%", escaped + "%", limit * 2])
        var seen = Set<String>()
        return Array(names.filter { seen.insert($0.lowercased()).inserted }.prefix(limit))
    }

    /// The note a `[[name]]` points at: by title or daily date, the most recently edited
    /// when several share the name.
    static func note(_ db: Database, named name: String) throws -> Capture? {
        try Capture
            .filter(sql: "kind = 'note' AND deletion IS NULL AND (title = ? COLLATE NOCASE OR daily_date = ?)",
                    arguments: [name, name])
            .order(Capture.Columns.updatedAt.desc)
            .fetchOne(db)
    }

    /// Whether following a `[[name]]` gets somewhere: a note by that name, or any day (its daily note).
    static func linkResolves(_ db: Database, name: String) throws -> Bool {
        try ObsidianImport.day(named: name) != nil || note(db, named: name) != nil
    }

    /// Reserve Ask's hex prefixes for capture IDs. Never guess between duplicates.
    static func noteLinks(_ db: Database, text: String) throws -> [CaptureSummary] {
        var result: [CaptureSummary] = []
        for match in text.matches(of: /\[\[([^\[\]\n]+)\]\]/) {
            let name = match.output.1.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            let rows: [CaptureSummary]
            if name.wholeMatch(of: /[0-9a-fA-F]{8}[0-9a-fA-F-]{0,28}/) != nil {
                rows = try captures(db, idPrefixes: [String(name.lowercased().prefix(AgentAnswer.prefixLength))])
                    .filter { $0.id.hasPrefix(name.lowercased()) }
            } else {
                rows = try Capture.filter(sql: "kind = 'note' AND deletion IS NULL AND (title = ? COLLATE NOCASE OR daily_date = ?)",
                                          arguments: [name, name])
                    .including(all: Capture.attachments).limit(2).asRequest(of: CaptureSummary.self).fetchAll(db)
            }
            if rows.count == 1, !result.contains(rows[0]) { result.append(rows[0]) }
        }
        return result
    }
}
