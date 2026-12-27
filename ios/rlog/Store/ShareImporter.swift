import AVFoundation
import GRDB
import UIKit
import UniformTypeIdentifiers

/// Turns the share extension's inbox folders (see ShareInbox) into done captures:
/// photos re-encoded to JPEG and audio to m4a, like everything else the app records.
/// Importing a folder twice is a no-op, since the capture id already exists.
nonisolated enum ShareImporter {
    /// Folders without a manifest are a share still being written, or one abandoned by a
    /// killed extension. The latter are cleared after a day.
    private static let staleAfter: TimeInterval = 86_400

    static func importPending(into db: AppDatabase) async -> [Capture] {
        guard let root = ShareInbox.root,
              let dirs = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.creationDateKey])
        else { return [] }

        var imported: [Capture] = []
        for dir in dirs {
            guard let data = try? Data(contentsOf: dir.appending(path: ShareInbox.manifestName)),
                  let manifest = try? ShareInbox.decoder.decode(ShareInbox.Manifest.self, from: data)
            else {
                let created = (try? dir.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                if Date().timeIntervalSince(created) > staleAfter { try? FileManager.default.removeItem(at: dir) }
                continue
            }
            do {
                if let capture = try await importCapture(manifest, from: dir, into: db) { imported.append(capture) }
                try? FileManager.default.removeItem(at: dir)
            } catch {
                Log.event("import", "share import failed for \(manifest.id): \(error)")
            }
        }
        return imported
    }

    private static func importCapture(_ m: ShareInbox.Manifest, from dir: URL,
                                      into db: AppDatabase) async throws -> Capture? {
        if try await db.writer.read({ try Capture.exists($0, key: m.id) }) { return nil }

        var attachments: [Attachment] = []
        for file in m.files {
            let src = dir.appending(path: file.name)
            switch file.kind {
            case .photo:
                guard let image = UIImage(contentsOfFile: src.path), let jpeg = PhotoProcessing.jpeg(from: image) else {
                    Log.event("import", "share import: unreadable image \(file.name)")
                    continue
                }
                let path = MediaStore.relativePath(captureId: m.id, attachmentId: file.id, ext: "jpg")
                try jpeg.write(to: try MediaStore.prepare(path), options: .atomic)
                attachments.append(Attachment(
                    id: file.id, captureId: m.id, kind: .photo, mime: "image/jpeg", bytes: jpeg.count,
                    durationS: nil, localPath: path, uploaded: false, createdAt: m.createdAt))
            case .audio:
                let path = MediaStore.relativePath(captureId: m.id, attachmentId: file.id, ext: "m4a")
                let dest = try MediaStore.prepare(path)
                try? FileManager.default.removeItem(at: dest)
                do {
                    if UTType(file.type)?.conforms(to: .mpeg4Audio) == true {
                        try FileManager.default.copyItem(at: src, to: dest)
                    } else {
                        // mp3, wav, Voice Memos' .qta…: the server and inbox only take m4a.
                        let asset = AVURLAsset(url: src)
                        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
                        else { throw CocoaError(.fileReadCorruptFile) }
                        try await export.export(to: dest, as: .m4a)
                    }
                } catch {
                    Log.event("import", "share import: unusable audio \(file.name): \(error)")
                    continue
                }
                let duration = try? await AVURLAsset(url: dest).load(.duration).seconds
                attachments.append(Attachment(
                    id: file.id, captureId: m.id, kind: .audio, mime: "audio/mp4", bytes: MediaStore.size(of: path),
                    durationS: duration ?? 0, localPath: path, uploaded: false, createdAt: m.createdAt))
            }
        }

        let capture = Capture(id: m.id, createdAt: m.createdAt, updatedAt: Date(), text: m.text, status: .done)
        guard !attachments.isEmpty || capture.text != nil else {
            try? FileManager.default.removeItem(at: MediaStore.root.appending(path: m.id))
            return nil
        }
        let rows = attachments
        try await db.writer.write { db in
            try capture.insert(db)
            for a in rows { try a.insert(db) }
        }
        return capture
    }
}
