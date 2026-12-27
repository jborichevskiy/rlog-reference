import Foundation

/// Media files live under Application Support/captures/{captureId}/{attachmentId}.{ext}.
nonisolated enum MediaStore {
    static let root: URL = {
        let base = try! FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let dir = testing ? FileManager.default.temporaryDirectory.appending(path: newID(), directoryHint: .isDirectory)
                          : base.appending(path: "captures", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Posted on the main thread when sync has written a file from another device.
    /// `object` is the file's relative path.
    static let fileArrived = Notification.Name("rlog.media.fileArrived")

    static func relativePath(captureId: String, attachmentId: String, ext: String) -> String {
        "\(captureId)/\(attachmentId).\(ext)"
    }

    static func url(for relativePath: String) -> URL {
        root.appending(path: relativePath)
    }

    /// Creates the capture's folder and returns the absolute URL for a new file.
    static func prepare(_ relativePath: String) throws -> URL {
        let url = url(for: relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    static func size(of relativePath: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url(for: relativePath).path)[.size]) as? Int
    }
}
