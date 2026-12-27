import Foundation
import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers

/// What the share sheet handed over, copied into a staging folder as it loads so SAVE
/// is just a few file moves. Photos and audio are kept as shared; the app converts them
/// (JPEG, m4a) on import, which keeps this process well under the extension memory limit.
@Observable
final class ShareModel {
    struct Item: Identifiable {
        let id: String
        let kind: ShareInbox.File.Kind
        let url: URL
        let type: UTType
        var thumbnail: UIImage?
    }

    var items: [Item] = []
    var text = ""
    var loading = true
    var saving = false
    var error: String?
    let createdAt = Date()

    @ObservationIgnored private let staging: URL?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(providers: [NSItemProvider]) {
        staging = ShareInbox.root?.appending(path: "staging-\(newID())", directoryHint: .isDirectory)
        loadTask = Task { await load(providers) }
    }

    var note: String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    var canSave: Bool { !saving && (loading || !items.isEmpty || note != nil) }

    private func load(_ providers: [NSItemProvider]) async {
        defer { loading = false }
        guard let staging else { error = "Can't reach rlog's shared folder."; return }
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            self.error = "Can't write to rlog's shared folder."
            return
        }

        // Text first, so the note is there to edit while files copy.
        var texts: [String] = []
        for p in providers {
            if let s = await ShareLoader.text(from: p) { texts.append(s) }
        }
        text = ([text] + texts).filter { !$0.isEmpty }.joined(separator: "\n")

        for p in providers {
            guard let (kind, type) = ShareLoader.media(in: p) else { continue }
            let id = newID()
            guard let (url, type) = await ShareLoader.copy(p, type: type, kind: kind, id: id, into: staging) else {
                error = "Couldn't read one of the shared items."
                continue
            }
            items.append(Item(id: id, kind: kind, url: url, type: type))
            if kind == .photo {
                let thumb = await Task.detached { ShareLoader.thumbnail(of: url) }.value
                if let i = items.firstIndex(where: { $0.id == id }) { items[i].thumbnail = thumb }
            }
        }
    }

    /// One capture holds the note, every photo and the first audio; any further audio
    /// becomes a capture of its own (one audio per capture, as in the app).
    func save() async -> Bool {
        saving = true
        await loadTask?.value
        guard let root = ShareInbox.root, let staging else { saving = false; return false }

        let photos = items.filter { $0.kind == .photo }
        let audio = items.filter { $0.kind == .audio }
        var groups = [photos + audio.prefix(1)]
        groups += audio.dropFirst().map { [$0] }

        do {
            for (i, group) in groups.enumerated() where !group.isEmpty || (i == 0 && note != nil) {
                let id = newID()
                let dir = root.appending(path: id, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for item in group {
                    try FileManager.default.moveItem(at: item.url, to: dir.appending(path: item.url.lastPathComponent))
                }
                let manifest = ShareInbox.Manifest(
                    id: id, createdAt: createdAt.addingTimeInterval(Double(i) / 1000), text: i == 0 ? note : nil,
                    files: group.map {
                        .init(id: $0.id, name: $0.url.lastPathComponent, kind: $0.kind, type: $0.type.identifier)
                    })
                // Written last: its presence marks the folder complete.
                try ShareInbox.encoder.encode(manifest).write(to: dir.appending(path: ShareInbox.manifestName),
                                                               options: .atomic)
            }
        } catch {
            self.error = "Couldn't save: \(error.localizedDescription)"
            saving = false
            return false
        }
        try? FileManager.default.removeItem(at: staging)
        ShareInbox.postDidSave()
        return true
    }

    func discard() {
        loadTask?.cancel()
        if let staging { try? FileManager.default.removeItem(at: staging) }
    }
}

private func newID() -> String { UUID().uuidString.lowercased() }

/// NSItemProvider plumbing. Nonisolated: its completion handlers run on background queues.
nonisolated enum ShareLoader {
    static func media(in p: NSItemProvider) -> (ShareInbox.File.Kind, UTType)? {
        if let t = p.registeredContentTypes.first(where: { $0.conforms(to: .image) }) { return (.photo, t) }
        if let t = p.registeredContentTypes.first(where: { $0.conforms(to: .audio) }) { return (.audio, t) }
        return nil
    }

    /// Plain text, or a web link (not a file's URL), when the item has no media.
    static func text(from p: NSItemProvider) async -> String? {
        guard media(in: p) == nil else { return nil }
        let types = p.registeredContentTypes
        if types.contains(where: { $0.conforms(to: .url) && !$0.conforms(to: .fileURL) }),
           let url = await object(URL.self, from: p), !url.isFileURL {
            return url.absoluteString
        }
        if types.contains(where: { $0.conforms(to: .plainText) }) {
            return await object(String.self, from: p)
        }
        return nil
    }

    private static func object<T: _ObjectiveCBridgeable & Sendable>(_: T.Type, from p: NSItemProvider) async -> T?
    where T._ObjectiveCType: NSItemProviderReading {
        await withCheckedContinuation { cont in
            _ = p.loadObject(ofClass: T.self) { @Sendable value, _ in cont.resume(returning: value) }
        }
    }

    /// Copies the shared file into `dir` as `{id}.{ext}`. Falls back to an in-memory
    /// image for sources that don't offer a file (some apps only hand over a UIImage).
    static func copy(_ p: NSItemProvider, type: UTType, kind: ShareInbox.File.Kind, id: String,
                     into dir: URL) async -> (URL, UTType)? {
        let dest = dir.appending(path: "\(id).\(type.preferredFilenameExtension ?? "bin")")
        let copied: Bool = await withCheckedContinuation { cont in
            _ = p.loadFileRepresentation(for: type, openInPlace: false) { @Sendable url, _, _ in
                guard let url else { cont.resume(returning: false); return }
                cont.resume(returning: (try? FileManager.default.copyItem(at: url, to: dest)) != nil)
            }
        }
        if copied { return (dest, type) }
        guard kind == .photo else { return nil }

        let data: Data? = await withCheckedContinuation { cont in
            _ = p.loadObject(ofClass: UIImage.self) { @Sendable image, _ in
                cont.resume(returning: (image as? UIImage)?.jpegData(compressionQuality: 0.9))
            }
        }
        let jpg = dir.appending(path: "\(id).jpg")
        guard let data, (try? data.write(to: jpg)) != nil else { return nil }
        return (jpg, .jpeg)
    }

    /// Downsampled straight from the file, so a 48 MP photo never decodes in full.
    static func thumbnail(of url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 192,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(UIImage.init(cgImage:))
    }
}
