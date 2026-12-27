import Foundation

/// Hand-off between the share extension and the app, through the App Group container.
/// The extension writes one folder per capture, `inbox/{captureId}/`, holding the media
/// files as shared plus `share.json`, which is written last: a folder without it is
/// incomplete. The app imports complete folders (ShareImporter) and deletes them.
nonisolated enum ShareInbox {
    static let appGroup = "group.com.example.rlog"
    static let manifestName = "share.json"
    /// Darwin notification the extension posts after a save, so a running app imports at once.
    static let didSave = "com.example.rlog.share.saved"

    static var root: URL? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        else { return nil }
        let dir = container.appending(path: "inbox", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    struct Manifest: Codable, Sendable {
        var id: String
        var createdAt: Date
        var text: String?
        var files: [File]
    }

    struct File: Codable, Sendable {
        enum Kind: String, Codable, Sendable { case audio, photo }
        /// Becomes the attachment id.
        var id: String
        /// File name inside the capture's folder.
        var name: String
        var kind: Kind
        /// UTType identifier the file was shared as, e.g. `public.png`.
        var type: String
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func postDidSave() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(didSave as CFString), nil, nil, true)
    }
}
