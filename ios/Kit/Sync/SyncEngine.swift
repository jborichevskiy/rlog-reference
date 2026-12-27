import Foundation
import GRDB
import Network

/// Sync with the hub. One run at a time; `kick()` while running schedules one more pass.
/// Order: requested deletes (captures, then single photos) → capture metadata (each reply
/// is the hub's merged version, adopted here) → attachment files, and JPEG previews of
/// HEIC ones → pull what changed on the hub (on the Mac, the phone's breadcrumbs too, for
/// its map) → download files from other devices → breadcrumbs.
/// A failed pass just leaves rows dirty for the next one. Captures marked for server
/// deletion are never uploaded again, so a delete can't be undone by a later sync.
actor SyncEngine {
    nonisolated enum Phase: Equatable, Sendable {
        case idle, checking, sending(captureID: String?), pulling, downloading(attachmentID: String)

        var description: String {
            switch self {
            case .idle: "Idle"
            case .checking: "Checking for pending changes"
            case .sending: "Sending local changes"
            case .pulling: "Fetching changes from the hub"
            case .downloading: "Downloading missing media"
            }
        }
    }

    nonisolated struct MediaProgress: Sendable {
        let total: Int
        var photosLeft: Int
        var audioLeft: Int
        var remaining: Int { photosLeft + audioLeft }
        var local: Int { total - remaining }
    }

    nonisolated struct Status: Sendable {
        var phase: Phase = .idle
        var running: Bool { phase != .idle }
        var media: MediaProgress?
        var retryAfter: Date?
        var lastSuccess: Date?
        var lastError: String?
        var pending = 0
        /// Photos still waiting for the Mac's local model to caption them.
        var undescribed = 0
    }

    private let db: AppDatabase
    private let onStatus: @Sendable @MainActor (Status) -> Void
    private var status = Status()

    private var running = false
    private var rerun = false
    private var failures = 0
    private var notBefore = Date.distantPast

    private let pathMonitor = NWPathMonitor()
    private var lastPathSatisfied = false
    /// On Wi-Fi or a cable, not cellular or a hotspot. Library photos can wait for it.
    private var unmetered = false

    init(db: AppDatabase, onStatus: @escaping @Sendable @MainActor (Status) -> Void) {
        self.db = db
        self.onStatus = onStatus
    }

    func startMonitoringNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let unmetered = path.status == .satisfied && !path.isExpensive
            Task { await self?.pathChanged(path.status == .satisfied, unmetered: unmetered) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "rlog.sync.path"))
    }

    private func pathChanged(_ satisfied: Bool, unmetered now: Bool) {
        defer { lastPathSatisfied = satisfied; unmetered = now }
        // Back online, or onto Wi-Fi with library photos that were waiting for it.
        if (satisfied && !lastPathSatisfied) || (now && !unmetered) { kick(force: true) }
    }

    /// `force` skips the backoff window and starts it over (network came back, the Mac woke,
    /// user tapped sync, capture finished), so one more failure waits seconds, not minutes.
    func kick(force: Bool = false) {
        if force { failures = 0; notBefore = .distantPast }
        if running { rerun = true; return }
        if !force && Date() < notBefore { return }
        running = true
        Task { await loop() }
    }

    private func loop() async {
        repeat {
            rerun = false
            await runOnce()
        } while rerun
        running = false
    }

    private func runOnce() async {
        guard let base = SyncSettings.serverURL, case let token = SyncSettings.token, !token.isEmpty else {
            await SyncActivity.shared.record("Server not configured", failed: true)
            await publish { $0.lastError = "Server not configured"; $0.phase = .idle }
            return
        }
        let api = APIClient(baseURL: base, token: token)
        await publish { $0.phase = .checking; $0.retryAfter = nil }
        do {
            try await syncDeletions(api)
            let unsupportedNotes = try await syncCaptures(api)
            try await uploadAttachments(api)
            await publish { $0.phase = .pulling }
            try await pull(api, server: base)
            #if os(macOS)
            try await pullLocations(api)
            #endif
            await publish { $0.phase = .checking }
            try await downloadMedia(api)
            try await syncLocations(api)

            if unsupportedNotes { await SyncActivity.shared.record("Notes waiting for hub upgrade", failed: true) }
            failures = 0
            notBefore = .distantPast
            await publish {
                $0.lastSuccess = Date()
                $0.lastError = unsupportedNotes ? "Notes are saved locally until the hub is upgraded." : nil
            }
        } catch {
            failures += 1
            let delay = min(pow(2, Double(failures)) * 2, 300) // 4s, 8s, … capped at 5 min
            notBefore = Date().addingTimeInterval(delay)
            let phase = status.phase.description
            let reason = error is DecodingError ? "Invalid server response" : "\((error as NSError).domain) \((error as NSError).code)"
            await SyncActivity.shared.record("\(phase) failed · \(reason)", failed: true)
            Log.event("sync", "failed (\(failures) in a row): \(error)")
            await publish { $0.lastError = error.localizedDescription }
        }
        let pending = (try? await pendingCount()) ?? 0
        let undescribed = (try? await undescribedCount()) ?? 0
        await publish {
            $0.phase = .idle
            $0.retryAfter = failures > 0 ? notBefore : nil
            $0.pending = pending
            $0.undescribed = undescribed
        }
    }

    // MARK: Steps

    private func syncDeletions(_ api: APIClient) async throws {
        let todo: [Capture] = try await db.writer.read { db in
            try Capture.filter(Capture.Columns.deletion != nil && Capture.Columns.remoteDeletedAt == nil).fetchAll(db)
        }
        for capture in todo {
            await publish { $0.phase = .sending(captureID: capture.id) }
            try await api.deleteCapture(capture.id)
            try await db.writer.write { db in
                if capture.deletion == .everywhere {
                    _ = try Capture.deleteOne(db, key: capture.id)
                } else {
                    try db.execute(sql: "UPDATE captures SET remote_deleted_at = ? WHERE id = ?",
                                   arguments: [Date(), capture.id])
                }
            }
        }
        // Single photos removed from captures that stay.
        let photos: [(id: String, captureID: String)] = try await db.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, capture_id FROM attachment_deletes")
                .map { (id: $0["id"], captureID: $0["capture_id"]) }
        }
        for photo in photos {
            await publish { $0.phase = .sending(captureID: photo.captureID) }
            try await api.deleteAttachment(captureId: photo.captureID, attachmentId: photo.id)
            try await db.writer.write { db in
                try db.execute(sql: "DELETE FROM attachment_deletes WHERE id = ?", arguments: [photo.id])
            }
        }
    }

    private func syncCaptures(_ api: APIClient) async throws -> Bool {
        let dirty: [(Capture, [Attachment])] = try await db.writer.read { db in
            let caps = try Capture
                .filter(Capture.Columns.status == Capture.Status.done.rawValue)
                .filter(Capture.Columns.deletion == nil)
                .filter(Capture.Columns.syncedUpdatedAt == nil || Capture.Columns.syncedUpdatedAt != Capture.Columns.updatedAt)
                .order(Capture.Columns.createdAt)
                .fetchAll(db)
            return try caps.map { c in
                (c, try Attachment.filter(Attachment.Columns.captureId == c.id).fetchAll(db))
            }
        }
        var unsupportedNotes = false
        for (capture, atts) in dirty {
            if unsupportedNotes && capture.kind == "note" { continue }
            let resp: APIClient.CaptureResponse
            do {
                await publish { $0.phase = .sending(captureID: capture.id) }
                resp = try await api.upsertCapture(.init(capture, atts))
            } catch let error as APIClient.HTTPError where capture.kind == "note" && error.status == 404 {
                // Old hub. Keep writing locally and finish the ordinary capture pass.
                unsupportedNotes = true
                continue
            }
            let presentIDs = Set(resp.attachments.filter(\.present).map(\.id))
            let removed = try await db.writer.write { db in
                if capture.kind == "note" {
                    return try AppDatabase.acceptNote(db, sent: capture, response: resp)
                }
                if let merged = resp.capture {
                    // The hub's version, merged with edits from elsewhere. If the capture
                    // changed while the request was in flight, applyRemote leaves it dirty.
                    return try AppDatabase.applyRemote(db, merged, pushed: capture.updatedAt)
                }
                // An older hub: only mark synced if nothing changed while in flight.
                try db.execute(
                    sql: "UPDATE captures SET synced_updated_at = ? WHERE id = ? AND updated_at = ?",
                    arguments: [capture.updatedAt, capture.id, capture.updatedAt])
                for id in presentIDs {
                    try db.execute(sql: "UPDATE attachments SET uploaded = 1 WHERE id = ?", arguments: [id])
                }
                return false
            }
            if removed { try? FileManager.default.removeItem(at: MediaStore.root.appending(path: capture.id)) }
        }
        return unsupportedNotes
    }

    private func uploadAttachments(_ api: APIClient) async throws {
        // Only for captures whose metadata the server has seen at least once. Photos from
        // the library are originals, a few MB each, and can be held back for Wi-Fi.
        let holdLibrary = LibraryImportSettings.wifiOnly && !unmetered
        let pending: [Attachment] = try await db.writer.read { db in
            try Attachment.fetchAll(db, sql: """
                SELECT a.* FROM attachments a JOIN captures c ON c.id = a.capture_id
                WHERE (a.uploaded = 0 OR a.preview_uploaded = 0) AND c.status = 'done'
                  AND c.synced_updated_at IS NOT NULL AND c.deletion IS NULL
                ORDER BY a.created_at
                """)
        }
        let ready = pending.filter { !(holdLibrary && $0.source == Attachment.librarySource) }
        if ready.count < pending.count {
            await SyncActivity.shared.record("\(pending.count - ready.count) library uploads waiting for Wi-Fi")
        }
        for att in ready {
            let file = MediaStore.url(for: att.localPath)
            guard FileManager.default.fileExists(atPath: file.path) else {
                await SyncActivity.shared.record("Missing file · \(att.id.prefix(8))", failed: true)
                if !att.uploaded { await publish { $0.lastError = "Missing file for attachment \(att.id.prefix(8))" } }
                continue
            }
            var accepted = true
            if !att.uploaded {
                await publish { $0.phase = .sending(captureID: att.captureId) }
                accepted = try await api.uploadAttachment(captureId: att.captureId, attachment: att, file: file)
            }
            var previewSent = false
            if accepted && att.needsPreview {
                // A browser can't show HEIC, so the inbox gets a JPEG to show in its place.
                // A video's is its first frame, which a blog post shows until it plays.
                if let jpeg = ImageFile.jpeg(at: file, maxEdge: 2048, quality: 0.8) ?? ImageFile.poster(at: file) {
                    await publish { $0.phase = .sending(captureID: att.captureId) }
                    accepted = try await api.uploadPreview(captureId: att.captureId, attachmentId: att.id, jpeg: jpeg)
                    previewSent = accepted
                } else {
                    previewSent = true // unreadable here: nothing to send, don't keep trying
                }
            }
            let (ok, preview) = (accepted, previewSent)
            try await db.writer.write { db in
                if ok {
                    try db.execute(sql: "UPDATE attachments SET uploaded = 1 WHERE id = ?", arguments: [att.id])
                    if preview {
                        try db.execute(sql: "UPDATE attachments SET preview_uploaded = 1 WHERE id = ?", arguments: [att.id])
                    }
                } else {
                    // Server lost or never got the metadata: force a re-post next pass.
                    try db.execute(sql: "UPDATE captures SET synced_updated_at = NULL WHERE id = ?",
                                   arguments: [att.captureId])
                }
            }
            if !accepted { rerun = true }
        }
    }

    /// Reads the hub's change feed from where it left off: edits, archives and deletes made
    /// elsewhere, and captures from other devices.
    private func pull(_ api: APIClient, server: URL) async throws {
        while true {
            let since = try await db.writer.read { try AppDatabase.pulledSeq($0, server: server) }
            let page = try await api.changes(since: since)
            let removed = try await db.writer.write { db in
                let removed = try page.changes.filter { try AppDatabase.applyRemote(db, $0) }.map(\.id)
                try AppDatabase.setPulledSeq(db, server: server, page.next)
                return removed
            }
            for id in removed { try? FileManager.default.removeItem(at: MediaStore.root.appending(path: id)) }
            if !page.more { return }
        }
    }

    /// Files from other devices: up to 20 a pass, newest first, then another pass.
    private func downloadMedia(_ api: APIClient) async throws {
        let remote: [Attachment] = try await db.writer.read { db in
            try Attachment.fetchAll(db, sql: """
                SELECT a.* FROM attachments a JOIN captures c ON c.id = a.capture_id
                WHERE a.remote_key IS NOT NULL AND c.deletion IS NULL
                ORDER BY a.created_at DESC
                """)
        }
        let todo = remote.filter { !FileManager.default.fileExists(atPath: MediaStore.url(for: $0.localPath).path) }
        let photos = todo.count { $0.kind == .photo }
        var progress = MediaProgress(total: remote.count, photosLeft: photos, audioLeft: todo.count - photos)
        for att in todo.prefix(20) {
            await publish {
                $0.phase = .downloading(attachmentID: att.id)
                $0.media = progress
            }
            let data = try await api.download(att)
            try data.write(to: try MediaStore.prepare(att.localPath), options: .atomic)
            // Only count a file after the atomic write succeeds.
            if att.kind == .photo { progress.photosLeft -= 1 } else { progress.audioLeft -= 1 }
            // Nothing in the database changes when a file lands, so tell the views showing it.
            let path = att.localPath
            await MainActor.run { NotificationCenter.default.post(name: MediaStore.fileArrived, object: path) }
        }
        await publish { $0.phase = .checking; $0.media = progress }
        if todo.count > 20 { rerun = true }
    }

    private func syncLocations(_ api: APIClient) async throws {
        while true {
            let batch: [LocationPoint] = try await db.writer.read { db in
                try LocationPoint.filter(LocationPoint.Columns.synced == false)
                    .order(LocationPoint.Columns.ts).limit(APIClient.locationsBatch).fetchAll(db)
            }
            guard !batch.isEmpty else { return }
            await publish { $0.phase = .sending(captureID: nil) }
            try await api.postLocations(batch)
            let ids = batch.map(\.id)
            try await db.writer.write { db in
                try LocationPoint.filter(keys: ids).updateAll(db, LocationPoint.Columns.synced.set(to: true))
            }
            if batch.count < APIClient.locationsBatch { return }
        }
    }

    /// Breadcrumbs the phone sent to the hub, for the Mac's map. The phone uploads them oldest
    /// first, so everything new is at or after the newest one already here.
    private func pullLocations(_ api: APIClient) async throws {
        var from: Date? = try await db.writer.read { db in
            try LocationPoint.order(LocationPoint.Columns.ts.desc).fetchOne(db)?.ts
        }
        while true {
            let page = try await api.locations(from: from)
            let points = page.compactMap { p in
                parseISO(p.ts).map {
                    LocationPoint(id: p.id, ts: $0, lat: p.lat, lon: p.lon, hAccuracy: p.h_accuracy,
                                  altitude: p.altitude, speed: p.speed, course: p.course, synced: true,
                                  trackId: p.track_id)
                }
            }
            try await db.writer.write { db in
                for point in points { try point.insert(db, onConflict: .ignore) }
            }
            guard page.count >= APIClient.locationsPage, let last = points.last?.ts, from.map({ last > $0 }) ?? true
            else { return }
            from = last
        }
    }

    /// Every photo with no caption: what the Mac's local model has left to do.
    private static let undescribedWhere = """
        c.kind IS NOT 'note' AND a.kind = 'photo' AND a.caption IS NULL AND c.status = 'done' AND c.deletion IS NULL
        """

    private func undescribedCount() async throws -> Int {
        try await db.writer.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM attachments a JOIN captures c ON c.id = a.capture_id
                WHERE \(Self.undescribedWhere)
                """) ?? 0
        }
    }

    private func pendingCount() async throws -> Int {
        try await db.writer.read { db in
            try Int.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM captures WHERE status = 'done' AND deletion IS NULL
                          AND (synced_updated_at IS NULL OR synced_updated_at != updated_at))
                     + (SELECT COUNT(*) FROM attachments a JOIN captures c ON c.id = a.capture_id
                          WHERE a.uploaded = 0 AND c.deletion IS NULL)
                     + (SELECT COUNT(*) FROM captures WHERE deletion IS NOT NULL AND remote_deleted_at IS NULL)
                     + (SELECT COUNT(*) FROM attachment_deletes)
                """) ?? 0
        }
    }

    private func publish(_ change: (inout Status) -> Void) async {
        change(&status)
        let s = status
        await onStatus(s)
    }
}
