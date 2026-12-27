import CoreLocation
import GRDB
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Brings photos that arrive in the phone's photo library into rlog, from the moment it's
/// turned on. Nothing from before that is touched.
///
/// - **What's new** comes from the library's own change history (a persistent change
///   token), so it means "added to this library since last time": camera shots,
///   screenshots, saved images, and photos from other devices arriving through iCloud.
/// - **`photo_imports`** remembers every asset seen. A photo deleted from rlog stays in
///   that table, so it's never brought in again; photos rlog's own camera saved to the
///   library are entered there as already done (see SaveToPhotos).
/// - **The file is the original** (HEIC, JPEG or PNG as the library has it, unedited),
///   with its metadata also copied into `attachments.meta`.
/// - **Photos taken close together share a capture:** one joins a capture that already
///   has a library photo taken within `gap` of it, otherwise it starts a new one.
///
/// iOS doesn't wake an app when a photo is taken, so this runs when the app opens, when
/// the library changes while the app is running, and on background breadcrumb wakes.
nonisolated enum PhotoLibraryImporter {
    /// Photos taken within this long of one already in a capture join that capture.
    static let gap: TimeInterval = 600
    /// Photos brought in per run; more than that waits for the next one.
    private static let perRun = 40

    enum Access { case full, limited, denied, notAsked }

    static var access: Access {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        case .notDetermined: .notAsked
        default: .denied
        }
    }

    struct Outcome: Sendable {
        /// New captures whose photos carried no location, and when they were taken.
        var unplaced: [(id: String, at: Date)] = []
        var imported = 0
        /// There's more waiting than one run takes.
        var more = false
    }

    // MARK: Where it left off

    private static let tokenKey = "libraryImportToken"
    private static let scannedKey = "libraryImportScannedAt"

    private static var token: PHPersistentChangeToken? {
        get {
            UserDefaults.standard.data(forKey: tokenKey).flatMap {
                try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: $0)
            }
        }
        set {
            let data = newValue.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
            UserDefaults.standard.set(data, forKey: tokenKey)
        }
    }

    /// Marks "now" as the starting point. Called when the setting is turned on.
    static func start() {
        token = PHPhotoLibrary.shared().currentChangeToken
        UserDefaults.standard.set(Date(), forKey: scannedKey)
    }

    // MARK: Run

    static func run(into db: AppDatabase) async -> Outcome {
        var outcome = Outcome()
        guard LibraryImportSettings.enabled, access == .full else { return outcome }
        do {
            try await queueNew(db)
            let pending: [String] = try await db.writer.read { db in
                try String.fetchAll(db, sql: "SELECT asset_id FROM photo_imports WHERE state = 'pending' ORDER BY at LIMIT 500")
            }
            guard !pending.isEmpty else { return outcome }

            var assets: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: pending, options: nil).enumerateObjects { asset, _, _ in assets.append(asset) }
            // Oldest first, so each photo finds the capture the one before it started.
            assets.sort { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
            let found = Set(assets.map(\.localIdentifier))
            for id in pending where !found.contains(id) { try await mark(db, id, "skipped") } // deleted since

            for asset in assets.prefix(perRun) {
                let screenshot = asset.mediaSubtypes.contains(.photoScreenshot)
                guard asset.mediaType == .image, !screenshot || LibraryImportSettings.includeScreenshots else {
                    try await mark(db, asset.localIdentifier, "skipped")
                    continue
                }
                do {
                    if let new = try await bringIn(asset, into: db) {
                        outcome.imported += 1
                        if let unplaced = new.unplaced { outcome.unplaced.append(unplaced) }
                    }
                } catch {
                    // Usually an original still in iCloud with no network. It stays pending.
                    Log.event("import", "library import: \(asset.localIdentifier) failed: \(error)")
                }
            }
            outcome.more = assets.count > perRun
        } catch {
            Log.event("import", "library import failed: \(error)")
        }
        return outcome
    }

    /// Adds assets that arrived since the last run to `photo_imports` as pending.
    private static func queueNew(_ db: AppDatabase) async throws {
        guard let since = token else { start(); return }
        var ids: Set<String> = []
        var next = since
        do {
            for change in try PHPhotoLibrary.shared().fetchPersistentChanges(since: since) {
                ids.formUnion(try change.changeDetails(for: PHObjectType.asset).insertedLocalIdentifiers)
                next = change.changeToken
            }
        } catch {
            // The library dropped history that far back (or was replaced): fall back to
            // photos taken since the last run, and start again from now.
            let scanned = UserDefaults.standard.object(forKey: scannedKey) as? Date ?? Date()
            next = PHPhotoLibrary.shared().currentChangeToken
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "creationDate > %@", scanned as NSDate)
            PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        }
        if !ids.isEmpty {
            let new = ids
            try await db.writer.write { db in
                for id in new {
                    try db.execute(sql: "INSERT OR IGNORE INTO photo_imports (asset_id, state, at) VALUES (?, 'pending', ?)",
                                   arguments: [id, Date()])
                }
            }
        }
        token = next
        UserDefaults.standard.set(Date(), forKey: scannedKey)
    }

    private static func mark(_ db: AppDatabase, _ assetID: String, _ state: String) async throws {
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE photo_imports SET state = ? WHERE asset_id = ? AND state = 'pending'",
                           arguments: [state, assetID])
        }
    }

    // MARK: One photo

    private struct Imported { var unplaced: (id: String, at: Date)? }

    /// Copies the asset's original file in and attaches it to a capture. Nil if the asset
    /// was claimed meanwhile (rlog's own camera just saved it).
    private static func bringIn(_ asset: PHAsset, into db: AppDatabase) async throws -> Imported? {
        let resources = PHAssetResource.assetResources(for: asset)
        // `.photo` is the original as shot. Edits made in Photos live in other resources.
        guard let resource = resources.first(where: { $0.type == .photo })
            ?? resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .alternatePhoto })
        else { throw CocoaError(.fileNoSuchFile) }

        let scratch = FileManager.default.temporaryDirectory.appending(path: "library-\(newID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true // an original that's only in iCloud
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: scratch, options: options)

        let meta = metadata(asset, resource, file: scratch)
        // The hub takes HEIC, JPEG and PNG. Anything else (RAW, GIF, WebP) becomes a JPEG
        // at full size; its metadata is still in `meta`.
        let type = resource.contentType
        let (mime, ext): (String, String) =
            type.conforms(to: .heic) ? ("image/heic", "heic")
            : type.conforms(to: .jpeg) ? ("image/jpeg", "jpg")
            : type.conforms(to: .png) ? ("image/png", "png")
            : ("", "")
        var converted: Data?
        if mime.isEmpty {
            guard let jpeg = ImageFile.jpeg(at: scratch, maxEdge: 20_000, quality: 0.9) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            converted = jpeg
        }

        let taken = asset.creationDate ?? Date()
        let assetID = asset.localIdentifier
        let target: String? = try await db.writer.read { db in
            try String.fetchOne(db, sql: """
                SELECT a.capture_id FROM attachments a JOIN captures c ON c.id = a.capture_id
                WHERE a.source = ? AND a.taken_at BETWEEN ? AND ?
                  AND c.status = 'done' AND c.deletion IS NULL AND c.archived_at IS NULL
                ORDER BY abs(julianday(a.taken_at) - julianday(?)) LIMIT 1
                """, arguments: [Attachment.librarySource, taken.addingTimeInterval(-gap), taken.addingTimeInterval(gap), taken])
        }
        let captureID = target ?? newID()
        let attID = newID()
        let path = MediaStore.relativePath(captureId: captureID, attachmentId: attID, ext: converted == nil ? ext : "jpg")
        let dest = try MediaStore.prepare(path)
        if let converted {
            try converted.write(to: dest, options: .atomic)
        } else {
            try FileManager.default.moveItem(at: scratch, to: dest)
        }

        let att = Attachment(
            id: attID, captureId: captureID, kind: .photo, mime: converted == nil ? mime : "image/jpeg",
            bytes: MediaStore.size(of: path), localPath: path, uploaded: false, createdAt: taken,
            source: Attachment.librarySource, takenAt: taken, meta: meta,
            previewUploaded: converted != nil || mime != "image/heic")
        let place = asset.location
        let inserted: Bool = try await db.writer.write { db in
            let state = try String.fetchOne(db, sql: "SELECT state FROM photo_imports WHERE asset_id = ?", arguments: [assetID])
            guard state == "pending" else { return false }
            if var capture = try Capture.fetchOne(db, key: captureID) {
                capture.updatedAt = Date() // so it posts again with the new photo
                try capture.update(db)
            } else {
                try Capture(
                    id: captureID, createdAt: taken, updatedAt: Date(),
                    lat: place?.coordinate.latitude, lon: place?.coordinate.longitude,
                    hAccuracy: place.flatMap { $0.horizontalAccuracy >= 0 ? $0.horizontalAccuracy : nil },
                    altitude: place.flatMap { $0.verticalAccuracy >= 0 ? $0.altitude : nil },
                    status: .done
                ).insert(db)
            }
            try att.insert(db)
            try db.execute(sql: "UPDATE photo_imports SET state = 'done', capture_id = ?, attachment_id = ? WHERE asset_id = ?",
                           arguments: [captureID, attID, assetID])
            return true
        }
        guard inserted else {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        return Imported(unplaced: target == nil && place == nil ? (captureID, taken) : nil)
    }

    // MARK: Metadata

    /// Everything known about the photo, as JSON text: what Photos says of the asset
    /// (`asset`), and the file's own properties as ImageIO reads them (`image`: its
    /// `{Exif}`, `{GPS}`, `{TIFF}`, `{MakerApple}` and the rest, under their own names).
    static func metadata(_ asset: PHAsset, _ resource: PHAssetResource, file: URL) -> String? {
        let iso = { (d: Date) in d.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
        var a: [String: Any] = [
            "id": asset.localIdentifier,
            "width": asset.pixelWidth, "height": asset.pixelHeight,
            "favorite": asset.isFavorite,
            "type": resource.contentType.identifier,
        ]
        if #available(iOS 27, *) { a["filename"] = resource.filename } else { a["filename"] = resource.originalFilename }
        if let d = asset.creationDate { a["created"] = iso(d) }
        if let d = asset.modificationDate { a["modified"] = iso(d) }
        if let d = asset.addedDate { a["added"] = iso(d) }
        if let burst = asset.burstIdentifier { a["burst"] = burst }
        let subtypes: [(PHAssetMediaSubtype, String)] = [
            (.photoScreenshot, "screenshot"), (.photoLive, "live"), (.photoHDR, "hdr"),
            (.photoPanorama, "panorama"), (.photoDepthEffect, "depth"),
        ]
        a["subtypes"] = subtypes.filter { asset.mediaSubtypes.contains($0.0) }.map(\.1)
        if let l = asset.location {
            var loc: [String: Any] = ["lat": l.coordinate.latitude, "lon": l.coordinate.longitude]
            if l.horizontalAccuracy >= 0 { loc["h_accuracy"] = l.horizontalAccuracy }
            if l.verticalAccuracy >= 0 { loc["altitude"] = l.altitude }
            if l.speed >= 0 { loc["speed"] = l.speed }
            if l.course >= 0 { loc["course"] = l.course }
            a["location"] = loc
        }
        var root: [String: Any] = ["asset": a]
        if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
            root["image"] = jsonSafe(props)
        }
        guard let clean = jsonSafe(root), JSONSerialization.isValidJSONObject(clean),
              let data = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// ImageIO's property lists hold things JSON can't (binary blobs, dates, NaN). Blobs
    /// are dropped; the rest is kept as numbers and text.
    private static func jsonSafe(_ value: Any) -> Any? {
        switch value {
        case let dict as [String: Any]:
            return dict.compactMapValues(jsonSafe)
        case let list as [Any]:
            return list.compactMap(jsonSafe)
        case is Data:
            return nil
        case let date as Date:
            return date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        case let text as String:
            return text
        case let number as NSNumber:
            return number.doubleValue.isFinite ? number : nil
        default:
            return String(describing: value)
        }
    }
}

/// Tells the app when the library changes while it's running.
final class PhotoLibraryWatcher: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: @Sendable () -> Void
    private var watching = false

    init(onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }

    /// Registering asks for library access, so only once it's been given.
    func start() {
        guard !watching, PhotoLibraryImporter.access == .full else { return }
        watching = true
        PHPhotoLibrary.shared().register(self)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) { onChange() }
}
