import Foundation
import GRDB

// IDs are lowercase UUID strings, generated on the phone. They match the server's
// primary keys, which is what makes every sync write an idempotent upsert.

nonisolated func newID() -> String { UUID().uuidString.lowercased() }

nonisolated struct Capture: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "captures"

    enum Status: String, Codable, Sendable {
        case recording, open, done
    }

    /// A delete the user asked for that involves the server. Once set, the capture
    /// never uploads again; SyncEngine sends the DELETE and records `remoteDeletedAt`.
    enum Deletion: String, Codable, Sendable {
        /// Server copy goes; the phone keeps it as "local only".
        case remote
        /// Media and text are already gone locally; the row is a tombstone until the
        /// server confirms, then it's removed.
        case everywhere
    }

    var id: String
    var createdAt: Date
    var updatedAt: Date
    var lat: Double?
    var lon: Double?
    var hAccuracy: Double?
    var altitude: Double?
    var text: String?
    var transcript: String?
    var status: Status
    /// The `updatedAt` value the server last accepted. Dirty when it differs from `updatedAt`.
    var syncedUpdatedAt: Date?
    var deletion: Deletion?
    var remoteDeletedAt: Date?
    /// Set when archived: kept and synced, but hidden from History by default.
    var archivedAt: Date?
    /// Local only: its photos' captions, one per line, so search can match them.
    /// Kept up to date by `AppDatabase.setCaption`.
    var captions: String?
    /// The hub revision this copy is based on: sent with the next push so the hub can
    /// merge, and nil until the hub has seen it.
    var rev: String?
    /// `Track.kind` for a track (an enhanced-location recording); nil for an ordinary capture.
    var kind: String?
    var title: String?
    var dailyDate: String?
    /// A track's end. Nil while it's still recording.
    var endedAt: Date?
    /// A track's length in metres, set when it ends.
    var distanceM: Double?

    var needsSync: Bool { deletion == nil && status == .done && syncedUpdatedAt != updatedAt }

    enum CodingKeys: String, CodingKey {
        case id, lat, lon, altitude, text, transcript, status, deletion, captions, rev, kind
        case title
        case dailyDate = "daily_date"
        case endedAt = "ended_at"
        case distanceM = "distance_m"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case hAccuracy = "h_accuracy"
        case syncedUpdatedAt = "synced_updated_at"
        case remoteDeletedAt = "remote_deleted_at"
        case archivedAt = "archived_at"
    }

    enum Columns {
        static let createdAt = Column(CodingKeys.createdAt)
        static let updatedAt = Column(CodingKeys.updatedAt)
        static let status = Column(CodingKeys.status)
        static let syncedUpdatedAt = Column(CodingKeys.syncedUpdatedAt)
        static let deletion = Column(CodingKeys.deletion)
        static let remoteDeletedAt = Column(CodingKeys.remoteDeletedAt)
        static let archivedAt = Column(CodingKeys.archivedAt)
    }

    static let attachments = hasMany(Attachment.self)
}

nonisolated struct Attachment: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "attachments"

    enum Kind: String, Codable, Sendable {
        case audio, photo
    }

    var id: String
    var captureId: String
    var kind: Kind
    var mime: String
    var bytes: Int?
    var durationS: Double?
    /// Path relative to MediaStore.root, e.g. `{captureId}/{id}.m4a`.
    var localPath: String
    var uploaded: Bool
    var createdAt: Date
    /// Model-written description of a photo, made by SyncEngine and synced with it.
    var caption: String?
    /// The model that wrote `caption`. Nil for older captions, where it wasn't recorded.
    var captionModel: String?
    /// Where the hub keeps the file (`/media/{key}`), once it has it. A file that came from
    /// another device is downloaded from there.
    var remoteKey: String?
    /// Where the photo came from when it wasn't made in rlog: `Attachment.librarySource` for
    /// one brought in from the photo library. Those are not captioned automatically.
    var source: String?
    /// When the photo was taken, by its own clock.
    var takenAt: Date?
    /// The file's own metadata (EXIF, GPS, camera, and what Photos knows of it), as JSON text.
    var meta: String?
    /// Local only: the hub has a JPEG preview of this file, or doesn't need one from here.
    /// Only a HEIC brought in on this device needs one sent, so browsers can show it, and
    /// an MP4, whose first frame is the still a blog post shows until the video plays.
    var previewUploaded = true

    /// `source` of a photo the importer brought in from the photo library.
    static let librarySource = "photos-library"

    static func wantsPreview(_ mime: String) -> Bool { mime == "image/heic" || mime == "video/mp4" }
    var needsPreview: Bool { Self.wantsPreview(mime) && !previewUploaded }

    enum CodingKeys: String, CodingKey {
        case id, kind, mime, bytes, uploaded, caption, source, meta
        case takenAt = "taken_at"
        case captionModel = "caption_model"
        case previewUploaded = "preview_uploaded"
        case remoteKey = "remote_key"
        case captureId = "capture_id"
        case durationS = "duration_s"
        case localPath = "local_path"
        case createdAt = "created_at"
    }

    enum Columns {
        static let captureId = Column(CodingKeys.captureId)
        static let kind = Column(CodingKeys.kind)
        static let uploaded = Column(CodingKeys.uploaded)
        static let createdAt = Column(CodingKeys.createdAt)
    }

    static let capture = belongsTo(Capture.self)
}

nonisolated struct LocationPoint: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "locations"

    var id: String
    var ts: Date
    var lat: Double
    var lon: Double
    var hAccuracy: Double?
    var altitude: Double?
    var speed: Double?
    var course: Double?
    var synced: Bool
    /// The track (a capture of kind `Track.kind`) this point was recorded for, if any.
    var trackId: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, ts, lat, lon, altitude, speed, course, synced
        case hAccuracy = "h_accuracy"
        case trackId = "track_id"
    }

    enum Columns {
        static let ts = Column(CodingKeys.ts)
        static let synced = Column(CodingKeys.synced)
        static let trackId = Column(CodingKeys.trackId)
    }
}

/// Row for the home-screen list.
nonisolated struct CaptureSummary: Decodable, FetchableRecord, Hashable, Identifiable, Sendable {
    var capture: Capture
    var attachments: [Attachment]
    var id: String { capture.id }

    var audio: Attachment? { attachments.first { $0.kind == .audio } }
    var photoCount: Int { attachments.count { $0.kind == .photo } }
    var fullySynced: Bool { !capture.needsSync && capture.status == .done && attachments.allSatisfy(\.uploaded) }
    /// Deleted from the server on purpose; lives only on this phone now.
    var isLocalOnly: Bool { capture.deletion == .remote }
}
