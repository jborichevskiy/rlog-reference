import Foundation

/// What the app hands the Home Screen widgets, through the App Group container: the most
/// recently edited notes. The app rewrites it when notes change (AppModel.observeRecentNotes);
/// the widgets only read it.
nonisolated enum RecentNotes {
    struct Item: Codable, Hashable, Sendable, Identifiable {
        var id: String
        var name: String
        /// "YYYY-MM-DD" for a daily note.
        var day: String?
        var updatedAt: Date
    }

    /// The large widget shows this many.
    static let limit = 7

    private static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ShareInbox.appGroup)?
            .appending(path: "recent-notes.json")
    }

    static func read() -> [Item] {
        guard let file, let data = try? Data(contentsOf: file) else { return [] }
        return (try? ShareInbox.decoder.decode([Item].self, from: data)) ?? []
    }

    static func write(_ items: [Item]) {
        guard let file, let data = try? ShareInbox.encoder.encode(items) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

/// The links a widget opens the app with. Handled in AppModel.open(_:).
nonisolated enum WidgetLink {
    static let scheme = "rlog"

    enum Capture: String, Sendable { case voice, photo, text, paste }

    static func capture(_ kind: Capture) -> URL { URL(string: "\(scheme)://capture/\(kind.rawValue)")! }

    static func note(id: String, day: String?) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "note"
        parts.queryItems = [URLQueryItem(name: "id", value: id)] + (day.map { [URLQueryItem(name: "day", value: $0)] } ?? [])
        return parts.url!
    }

    enum Destination: Equatable, Sendable {
        case capture(Capture)
        case note(id: String, day: String?)
    }

    static func destination(_ url: URL) -> Destination? {
        guard url.scheme == scheme, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        switch parts.host {
        case "capture":
            return Capture(rawValue: url.lastPathComponent).map(Destination.capture)
        case "note":
            let query = parts.queryItems ?? []
            guard let id = query.first(where: { $0.name == "id" })?.value, !id.isEmpty else { return nil }
            return .note(id: id, day: query.first { $0.name == "day" }?.value)
        default:
            return nil
        }
    }
}
