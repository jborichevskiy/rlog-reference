import CoreLocation
import GRDB

/// A track: an enhanced-location recording, for a hike worth a precise path. It's a capture
/// of kind `Track.kind` (so it has a note, sits in History, and syncs like any other), from
/// `createdAt` to `endedAt`. Its points are the breadcrumbs taken meanwhile, about one a
/// second, each carrying the capture's id as `trackId`.
nonisolated enum Track {
    static let kind = "track"

    /// Standing still, GPS wanders a few metres either way. Length only counts a move once
    /// it's this far from the last point counted, and only from fixes at least this good.
    static let stride: CLLocationDistance = 5
    static let countedAccuracy: CLLocationAccuracy = 50

    static func points(_ db: Database, id: String) throws -> [LocationPoint] {
        try LocationPoint.filter(LocationPoint.Columns.trackId == id).order(LocationPoint.Columns.ts).fetchAll(db)
    }

    /// Length along the points, in metres.
    static func meters(_ points: [LocationPoint]) -> CLLocationDistance {
        var odometer = Odometer()
        for p in points {
            odometer.add(CLLocation(latitude: p.lat, longitude: p.lon), accuracy: p.hAccuracy ?? 0)
        }
        return odometer.meters
    }

    /// Adds up a path a point at a time.
    struct Odometer: Sendable {
        private(set) var meters: CLLocationDistance = 0
        private var anchor: CLLocation?

        mutating func add(_ loc: CLLocation, accuracy: CLLocationAccuracy) {
            guard accuracy <= Track.countedAccuracy else { return }
            guard let from = anchor else { anchor = loc; return }
            let step = loc.distance(from: from)
            if step >= Track.stride { meters += step; anchor = loc }
        }
    }

    /// Logs made while the track was recording that have a location, oldest first.
    static func logs(_ db: Database, during track: Capture) throws -> [Capture] {
        try Capture
            .filter(sql: "kind IS NOT 'note'")
            .filter(Capture.Columns.createdAt >= track.createdAt && Capture.Columns.createdAt <= (track.endedAt ?? Date()))
            .filter(Column("id") != track.id)
            .filter(Column("lat") != nil && Column("lon") != nil)
            .filter(Capture.Columns.deletion == nil || Capture.Columns.deletion != Capture.Deletion.everywhere.rawValue)
            .order(Capture.Columns.createdAt)
            .fetchAll(db)
    }

    static func miles(_ meters: CLLocationDistance) -> String {
        String(format: meters < 16093 ? "%.2f MI" : "%.1f MI", meters / 1609.344)
    }

    /// "1:20:05", or "12:40" under an hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

nonisolated extension Capture {
    var isTrack: Bool { kind == Track.kind }
    /// A track that hasn't ended.
    var isRecordingTrack: Bool { isTrack && endedAt == nil }

    /// "TRACK · 3.20 MI · 1:20:05", or "TRACK · RECORDING" until it ends.
    var trackSummary: String {
        guard let endedAt else { return "TRACK · RECORDING" }
        return (["TRACK"] + [distanceM.map(Track.miles), Track.clock(endedAt.timeIntervalSince(createdAt))].compactMap { $0 })
            .joined(separator: " · ")
    }
}
