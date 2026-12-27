import Foundation

/// A row of browsing history as the apps show it: one visit, or a run of visits to the
/// same page folded into its first. Visits live only on the hub, so every list of them is
/// a request (`VisitRow.load`).
nonisolated struct VisitRow: Identifiable, Sendable {
    let visit: APIClient.Visit
    let date: Date
    /// The link's host without a leading "www.".
    let host: String
    /// Visits folded into this row, itself included.
    var count = 1
    var seconds: Double
    var id: String { visit.id }

    var title: String { visit.title ?? visit.url }
    var url: URL? { URL(string: visit.url) }
    /// "", "40s", "12m", "1h 5m".
    var duration: String {
        switch seconds {
        case ..<1: ""
        case ..<60: "\(Int(seconds))s"
        case ..<3600: "\(Int(seconds / 60))m"
        default: "\(Int(seconds / 3600))h \(Int(seconds / 60) % 60)m"
        }
    }

    /// The text of the page at `url` as the hub has it, or nil when it has none.
    static func pageText(url: String) async throws -> APIClient.PageText? {
        guard let base = SyncSettings.serverURL, case let token = SyncSettings.token, !token.isEmpty else {
            throw NotConfigured()
        }
        return try await APIClient(baseURL: base, token: token).pageText(url: url)
    }

    /// A search excerpt as text, with each match (between U+0002 and U+0003) in `mark`.
    static func excerpt(_ raw: String, mark: (inout AttributedString) -> Void) -> AttributedString {
        var out = AttributedString()
        for (i, part) in raw.split(separator: "\u{2}", omittingEmptySubsequences: false).enumerated() {
            guard i > 0 else { out += AttributedString(String(part)); continue }
            let halves = part.split(separator: "\u{3}", maxSplits: 1, omittingEmptySubsequences: false)
            var hit = AttributedString(String(halves[0]))
            mark(&hit)
            out += hit
            if halves.count > 1 { out += AttributedString(String(halves[1])) }
        }
        return out
    }

    struct NotConfigured: LocalizedError {
        var errorDescription: String? { "Server not configured" }
    }

    /// Visits before `before`, newest first, with every word of `query` in the title, the link or the page's text.
    static func load(query: String = "", before: Date? = nil, limit: Int = APIClient.visitsPage) async throws -> [VisitRow] {
        guard let base = SyncSettings.serverURL, case let token = SyncSettings.token, !token.isEmpty else {
            throw NotConfigured()
        }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await APIClient(baseURL: base, token: token).visits(query: words, before: before, limit: limit)
            .compactMap { v in
                guard let date = parseISO(v.ts) else { return nil }
                let host = URLComponents(string: v.url)?.host ?? ""
                return VisitRow(visit: v, date: date, host: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host,
                                seconds: v.duration_s ?? 0)
            }
    }

    /// `older` joined to `rows`, without the ones already there: `before` is exclusive, but
    /// two visits can share a millisecond.
    static func appending(_ older: [VisitRow], to rows: [VisitRow]) -> [VisitRow] {
        let have = Set(rows.suffix(50).map(\.id))
        return rows + older.filter { !have.contains($0.id) }
    }

    /// Newest first in, so a run's last row is its earliest visit: that one stays, with the
    /// run's count and total time.
    static func collapsed(_ rows: [VisitRow]) -> [VisitRow] {
        var out: [VisitRow] = []
        for r in rows {
            if let last = out.last, last.visit.url == r.visit.url, last.visit.device == r.visit.device {
                var first = r
                first.count = last.count + 1
                first.seconds = last.seconds + r.seconds
                out[out.count - 1] = first
            } else {
                out.append(r)
            }
        }
        return out
    }
}
