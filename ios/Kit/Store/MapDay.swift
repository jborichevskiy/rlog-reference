import CoreLocation
import GRDB
import MapKit

/// One day for the map (History → MAP on the phone, Map on the Mac): the breadcrumb track
/// plus every log that has a location.
nonisolated struct MapDay: Equatable, Sendable {
    /// Start of the day this was fetched for; nil for the empty placeholder.
    var day: Date?
    var points: [LocationPoint] = []
    /// Logs with a location, oldest first (pin numbers follow this order).
    var logs: [CaptureSummary] = []

    /// A gap this long between breadcrumbs starts a new line rather than drawing across it.
    static let breakAfter: TimeInterval = 15 * 60

    struct Segment: Identifiable {
        /// The first breadcrumb's id, so MapKit never reuses a polyline across days.
        let id: String
        var coords: [CLLocationCoordinate2D]
    }

    var segments: [Segment] {
        var out: [Segment] = []
        var last: Date?
        for p in points {
            let c = CLLocationCoordinate2D(latitude: p.lat, longitude: p.lon)
            if let last, p.ts.timeIntervalSince(last) <= Self.breakAfter, !out.isEmpty {
                out[out.count - 1].coords.append(c)
            } else {
                out.append(Segment(id: p.id, coords: [c]))
            }
            last = p.ts
        }
        return out
    }

    var meters: CLLocationDistance {
        segments.reduce(0) { total, seg in
            zip(seg.coords, seg.coords.dropFirst()).reduce(total) { sum, pair in
                sum + CLLocation(latitude: pair.0.latitude, longitude: pair.0.longitude)
                    .distance(from: CLLocation(latitude: pair.1.latitude, longitude: pair.1.longitude))
            }
        }
    }

    /// Fits the track and pins with some margin, never closer than a few blocks.
    /// Nil when the day has neither.
    var region: MKCoordinateRegion? {
        let coords = points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            + logs.compactMap(\.coordinate)
        guard let first = coords.first else { return nil }
        var (minLat, maxLat, minLon, maxLon) = (first.latitude, first.latitude, first.longitude, first.longitude)
        for c in coords {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max((maxLat - minLat) * 1.4, 0.008),
                                    longitudeDelta: max((maxLon - minLon) * 1.4, 0.008))
        return MKCoordinateRegion(center: center, span: span)
    }

    /// What a map of days depends on: the breadcrumbs, and where and when each capture is.
    /// Not a capture's words, so typing in a note (a save per keystroke, each of which reruns
    /// every observation that reads what it wrote) doesn't reload a day's whole track.
    static var observed: [any DatabaseRegionConvertible] {
        [LocationPoint.all(), Attachment.all(),
         Capture.select(Column("kind"), Column("lat"), Column("lon"), Capture.Columns.createdAt,
                        Capture.Columns.archivedAt, Capture.Columns.deletion)]
    }

    static func fetch(_ db: Database, for day: Date) throws -> MapDay {
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)!
        let points = try LocationPoint
            .filter(LocationPoint.Columns.ts >= start && LocationPoint.Columns.ts < end)
            .order(LocationPoint.Columns.ts)
            .fetchAll(db)
        let logs = try Capture
            .filter(sql: "kind IS NOT 'note'")
            .filter(Capture.Columns.createdAt >= start && Capture.Columns.createdAt < end)
            .filter(Column("lat") != nil && Column("lon") != nil)
            .filter(Capture.Columns.deletion == nil || Capture.Columns.deletion != Capture.Deletion.everywhere.rawValue)
            .filter(Capture.Columns.archivedAt == nil)
            .including(all: Capture.attachments.order(Attachment.Columns.createdAt))
            .order(Capture.Columns.createdAt)
            .asRequest(of: CaptureSummary.self)
            .fetchAll(db)
        return MapDay(day: start, points: points, logs: logs)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Local days with breadcrumbs or located logs, newest first, plus today.
    static func days(_ db: Database) throws -> [Date] {
        let rows = try String.fetchAll(db, sql: """
            SELECT date(ts, 'localtime') AS d FROM locations
            UNION
            SELECT date(created_at, 'localtime') FROM captures
              WHERE kind IS NOT 'note' AND lat IS NOT NULL AND archived_at IS NULL AND (deletion IS NULL OR deletion != 'everywhere')
            ORDER BY d DESC
            """)
        let cal = Calendar.current
        var days = rows.compactMap { dayFormatter.date(from: $0) }.map { cal.startOfDay(for: $0) }
        let today = cal.startOfDay(for: Date())
        if !days.contains(today) { days.insert(today, at: 0) }
        return days.sorted(by: >)
    }

    /// The newest breadcrumb of all, for somewhere to look on a day with nothing.
    static func lastFix(_ db: Database) throws -> CLLocationCoordinate2D? {
        try LocationPoint.order(LocationPoint.Columns.ts.desc).fetchOne(db)
            .map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
    }
}

nonisolated extension CaptureSummary {
    var coordinate: CLLocationCoordinate2D? {
        guard let lat = capture.lat, let lon = capture.lon else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}
