import Foundation

/// Thin HTTP client for the capture server. See server/app.ts for the routes.
nonisolated struct APIClient: Sendable {
    let baseURL: URL
    let token: String
    var session: URLSession = .shared

    struct HTTPError: LocalizedError {
        let status: Int
        let body: String
        var errorDescription: String? { "HTTP \(status): \(body.prefix(200))" }
        /// The hub's own words (`{"error": "…"}`), when it sent any.
        var reason: String? {
            (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["error"] as? String
        }
    }

    // MARK: Payloads (snake_case, ISO 8601 with milliseconds)

    struct CapturePayload: Encodable {
        struct Att: Encodable {
            let id: String, kind: String, mime: String
            let bytes: Int?
            let duration_s: Double?
            let caption: String?
            let caption_model: String?
            let source: String?
            let taken_at: String?
            let meta: JSONBlob?
        }
        let id: String
        let created_at: String, updated_at: String
        let lat: Double?, lon: Double?, h_accuracy: Double?, altitude: Double?
        let text: String?, transcript: String?
        let archived_at: String?
        /// Track fields. Left out of the JSON when nil, which the hub reads as "unchanged".
        let title: String?, daily_date: String?
        let kind: String?, ended_at: String?, distance_m: Double?
        let attachments: [Att]
        /// The revision this edit started from, so the hub can merge it with edits made elsewhere.
        let base_rev: String?
        let device: String

        init(_ c: Capture, _ atts: [Attachment], device: String = SyncSettings.deviceID) {
            id = c.id
            created_at = iso(c.createdAt)
            updated_at = iso(c.updatedAt)
            lat = c.lat; lon = c.lon; h_accuracy = c.hAccuracy; altitude = c.altitude
            text = c.text; transcript = c.transcript
            archived_at = c.archivedAt.map(iso)
            title = c.title; daily_date = c.dailyDate
            kind = c.kind; ended_at = c.endedAt.map(iso); distance_m = c.distanceM
            attachments = atts.map {
                Att(id: $0.id, kind: $0.kind.rawValue, mime: $0.mime, bytes: $0.bytes, duration_s: $0.durationS,
                    caption: $0.caption, caption_model: $0.captionModel, source: $0.source, taken_at: $0.takenAt.map(iso),
                    meta: $0.meta.flatMap(JSONBlob.init(text:)))
            }
            base_rev = c.rev
            self.device = device
        }
    }

    struct CaptureResponse: Decodable {
        struct Att: Decodable { let id: String; let present: Bool }
        let attachments: [Att]
        /// The capture after the hub merged this push in; adopt it.
        let capture: RemoteCapture?
        /// Deleted on the hub (from another device): drop it here too.
        let deleted: Bool?
        let note_received: Bool?
        let recovery: RemoteCapture?
    }

    /// A capture as the hub has it, from a push reply or the change feed.
    struct RemoteCapture: Decodable, Sendable {
        struct Att: Decodable, Sendable {
            let id: String, kind: String, mime: String
            let bytes: Int?
            let duration_s: Double?
            let blob_key: String
            let present: Bool
            let caption: String?
            /// The model that wrote the caption, when the hub knows.
            var caption_model: String? = nil
            var source: String? = nil
            var taken_at: String? = nil
            var meta: JSONBlob? = nil
            /// Set once the hub has a JPEG preview of a file browsers can't show.
            var preview_key: String? = nil
        }
        let id: String
        let created_at: String, updated_at: String
        let lat: Double?, lon: Double?, h_accuracy: Double?, altitude: Double?
        let text: String?, transcript: String?
        let archived_at: String?
        var title: String? = nil
        var daily_date: String? = nil
        var kind: String? = nil
        var ended_at: String? = nil
        var distance_m: Double? = nil
        let rev: String?
        let deleted: Bool
        let attachments: [Att]
        /// Photos removed from this capture on another device: drop them here too.
        var deleted_attachments: [String]? = nil
    }

    struct ChangesPage: Decodable, Sendable {
        let changes: [RemoteCapture]
        /// Pass back as `since` next time.
        let next: Int
        let more: Bool
    }

    struct LocationPayload: Encodable {
        let id: String, ts: String, lat: Double, lon: Double
        let h_accuracy: Double?, altitude: Double?, speed: Double?, course: Double?
        let track_id: String?

        init(_ p: LocationPoint) {
            id = p.id; ts = iso(p.ts); lat = p.lat; lon = p.lon
            h_accuracy = p.hAccuracy; altitude = p.altitude; speed = p.speed; course = p.course
            track_id = p.trackId
        }
    }

    // MARK: Calls

    func health() async throws {
        // /api/captures checks auth too, unlike /api/health.
        _ = try await send(request("GET", "api/captures?limit=1"), "Check connection")
    }

    func upsertCapture(_ payload: CapturePayload) async throws -> CaptureResponse {
        var req = request("POST", payload.kind == "note" ? "api/notes" : "api/captures")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        return try JSONDecoder().decode(CaptureResponse.self, from: try await send(req, "Push \(payload.kind ?? "capture") · \(payload.id.prefix(8))"))
    }

    /// Returns false on 409 (server doesn't know the attachment yet → re-post metadata).
    func uploadAttachment(captureId: String, attachment: Attachment, file: URL) async throws -> Bool {
        var req = request("PUT", "api/captures/\(captureId)/attachments/\(attachment.id)")
        req.setValue(attachment.mime, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        do {
            _ = try await tracked("Upload \(attachment.kind.rawValue) · \(attachment.id.prefix(8))") {
                try await session.upload(for: req, fromFile: file)
            }
            return true
        } catch let error as HTTPError where error.status == 409 { return false }
    }

    /// A JPEG the inbox can show in place of a file browsers can't (HEIC).
    /// Returns false on 409, as `uploadAttachment` does.
    func uploadPreview(captureId: String, attachmentId: String, jpeg: Data) async throws -> Bool {
        var req = request("PUT", "api/captures/\(captureId)/attachments/\(attachmentId)/preview")
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        do {
            _ = try await tracked("Upload preview · \(attachmentId.prefix(8))") {
                try await session.upload(for: req, from: jpeg)
            }
            return true
        } catch let error as HTTPError where error.status == 409 { return false }
    }

    /// Removes one attachment from a capture that stays. 200 even if the hub never had it.
    func deleteAttachment(captureId: String, attachmentId: String) async throws {
        _ = try await send(request(
            "DELETE", "api/captures/\(captureId)/attachments/\(attachmentId)?device=\(SyncSettings.deviceID)"), "Delete attachment · \(attachmentId.prefix(8))")
    }

    /// Deletes the capture everywhere; other devices learn of it from the change feed.
    /// 200 even if the server never had it.
    func deleteCapture(_ id: String) async throws {
        _ = try await send(request("DELETE", "api/captures/\(id)?device=\(SyncSettings.deviceID)"), "Delete capture · \(id.prefix(8))")
    }

    /// Captures changed on the hub since `since` (a number from the previous page's `next`).
    func changes(since: Int, limit: Int = 200) async throws -> ChangesPage {
        let data = try await send(request("GET", "api/changes?notes=1&since=\(since)&limit=\(limit)"), "Pull changes since \(since)")
        return try JSONDecoder().decode(ChangesPage.self, from: data)
    }

    /// A file the hub has, by its key.
    func download(_ attachment: Attachment) async throws -> Data {
        guard let key = attachment.remoteKey else { throw URLError(.badURL) }
        var req = request("GET", "media/\(key)")
        req.timeoutInterval = 300
        let date = attachment.createdAt.formatted(date: .abbreviated, time: .omitted)
        return try await send(req, "Download \(attachment.kind.rawValue) · \(date) · \(attachment.id.prefix(8))")
    }

    func postLocations(_ points: [LocationPoint]) async throws {
        var req = request("POST", "api/locations")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(points.map(LocationPayload.init))
        _ = try await send(req, "Push \(points.count) locations")
    }

    struct RemoteLocation: Decodable {
        let id: String, ts: String, lat: Double, lon: Double
        let h_accuracy: Double?, altitude: Double?, speed: Double?, course: Double?
        var track_id: String? = nil
    }

    /// The hub's cap on one `POST /api/locations`.
    static let locationsBatch = 1000

    /// Breadcrumbs from `from` on, oldest first, at most `locationsPage` of them.
    func locations(from: Date?) async throws -> [RemoteLocation] {
        struct Page: Decodable { let locations: [RemoteLocation] }
        let req = request("GET", "api/locations" + (from.map { "?from=" + iso($0) } ?? ""))
        return try JSONDecoder().decode(Page.self, from: try await send(req, "Pull locations")).locations
    }

    /// The hub's cap on one `GET /api/locations` reply.
    static let locationsPage = 20000

    /// A page visit from a browser's history. They live only on the hub (see collector/history.ts).
    struct Visit: Decodable, Identifiable, Sendable {
        let id: String, ts: String, url: String
        let title: String?
        let device: String, browser: String
        let duration_s: Double?
        /// From a search: the part of the page's text that matched, each match between
        /// U+0002 and U+0003. nil when the page's text didn't match or the hub doesn't have it.
        var excerpt: String?
    }

    /// The text of a page as the browser extension last read it (collector/extension).
    struct PageText: Decodable, Sendable {
        let url: String, text: String, captured_at: String
        let chars: Int
    }

    /// The text the hub has for this page, or nil when it has none.
    func pageText(url: String) async throws -> PageText? {
        struct Reply: Decodable { let page: PageText? }
        var parts = URLComponents()
        parts.queryItems = [URLQueryItem(name: "url", value: url)]
        let q = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return try JSONDecoder().decode(Reply.self, from: try await send(request("GET", "api/pages?" + q), "Page text")).page
    }

    /// The hub's cap on one `GET /api/visits` reply.
    static let visitsPage = 5000

    /// Visits before `before`, newest first, with every word of `query` in the title, the URL or the page's text.
    func visits(query: String = "", before: Date? = nil, limit: Int = visitsPage) async throws -> [Visit] {
        struct Page: Decodable { let visits: [Visit] }
        var parts = URLComponents()
        parts.queryItems = [URLQueryItem(name: "limit", value: String(limit))]
            + (query.isEmpty ? [] : [URLQueryItem(name: "q", value: query)])
            + (before.map { [URLQueryItem(name: "to", value: iso($0))] } ?? [])
        // URLComponents leaves "+" alone, which the hub would read as a space.
        let q = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return try JSONDecoder().decode(Page.self, from: try await send(request("GET", "api/visits?" + q), "Browsing history")).visits
    }

    /// Where a note can be read as a blog post on the hub's preview of the blog.
    struct PostPreview: Decodable, Sendable {
        let url: String
        /// What came out wrong, e.g. a photo the hub has no file for yet.
        let problems: [String]
        /// False when the preview site isn't answering.
        let running: Bool
    }

    /// Has the hub write the note into its preview of the blog, where it then follows the
    /// note as edits sync. Throws `HTTPError` 404 while the hub doesn't have the note yet.
    func previewPost(note id: String) async throws -> PostPreview {
        try JSONDecoder().decode(PostPreview.self, from: try await send(request("POST", "api/notes/\(id)/preview"), "Blog preview · \(id.prefix(8))"))
    }

    /// A note's pull request on the blog's repository and Cloudflare's preview build of it.
    struct PostStatus: Decodable, Sendable {
        struct PR: Decodable, Sendable {
            let number: Int
            let url: String
            /// open, merged or closed. Absent in a publish reply, where it's open.
            var state: String? = nil
        }
        var pr: PR? = nil
        /// none, building, ready or failed.
        var build: String? = nil
        var preview: String? = nil
        /// From publishing: false when the blog already has exactly this post.
        var changed: Bool? = nil
    }

    /// Opens, or updates, the note's pull request on the blog.
    func publishPost(note id: String) async throws -> PostStatus {
        var req = request("POST", "api/notes/\(id)/publish")
        req.timeoutInterval = 180 // photos are uploaded to GitHub one by one
        return try JSONDecoder().decode(PostStatus.self, from: try await send(req, "Publish · \(id.prefix(8))"))
    }

    func postStatus(note id: String) async throws -> PostStatus {
        try JSONDecoder().decode(PostStatus.self, from: try await send(request("GET", "api/notes/\(id)/post"), "Post status · \(id.prefix(8))"))
    }

    // MARK: Plumbing

    private func request(_ method: String, _ path: String) -> URLRequest {
        var req = URLRequest(url: URL(string: baseURL.absoluteString + "/" + path)!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 30
        return req
    }

    private func send(_ req: URLRequest, _ label: String) async throws -> Data {
        try await tracked(label) { try await session.data(for: req) }
    }

    private func tracked(_ label: String, perform: () async throws -> (Data, URLResponse)) async throws -> Data {
        let id = await SyncActivity.shared.begin(label)
        do {
            let (data, response) = try await perform()
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                throw HTTPError(status: code, body: String(decoding: data, as: UTF8.self))
            }
            await SyncActivity.shared.finish(id, "HTTP \(code)")
            return data
        } catch {
            let result = (error as? HTTPError).map { "HTTP \($0.status)" }
                ?? (error as? URLError)?.localizedDescription ?? "Request failed"
            await SyncActivity.shared.finish(id, result, failed: true)
            throw error
        }
    }
}

private nonisolated func iso(_ d: Date) -> String {
    d.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}
