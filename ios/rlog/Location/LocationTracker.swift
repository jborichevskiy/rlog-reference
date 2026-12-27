import CoreLocation
import GRDB
import Observation

/// Continuous breadcrumbs via CLLocationManager background updates. With "Always"
/// authorization and `showsBackgroundLocationIndicator = false` there's no blue pill
/// (CLBackgroundActivitySession would force one).
///
/// - Standard updates, auto-paused by iOS when stationary.
/// - Significant-change monitoring: relaunches the app after termination and un-pauses
///   standard updates when movement resumes.
/// - Visit monitoring: records dwell spots cheaply.
///
/// A track (`beginTrack`, from tapping the coordinates on Home) switches the same manager
/// to its best accuracy, about a point a second, until `endTrack`. Those points take the
/// place of the usual breadcrumbs and carry the track's id. iOS shows the blue location
/// indicator meanwhile, which says it's on.
@Observable
final class LocationTracker: NSObject, CLLocationManagerDelegate {
    static let minDistance: CLLocationDistance = 25
    static let minInterval: TimeInterval = 60
    static let maxAccuracy: CLLocationAccuracy = 100
    /// While a track records: a point when it has moved this far, or this long has passed
    /// (so a rest isn't a point every second), from fixes no worse than `trackAccuracy`.
    static let trackDistance: CLLocationDistance = 2
    static let trackInterval: TimeInterval = 10
    static let trackAccuracy: CLLocationAccuracy = 65
    private static let enabledKey = "trackingEnabled"
    private static let trackKey = "activeTrackID"

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            // A track keeps recording with breadcrumbs off; it was asked for by hand.
            enabled || activeTrackID != nil ? start() : stop()
        }
    }
    /// The track being recorded, if any. Kept across launches, so a relaunch carries on.
    private(set) var activeTrackID: String?
    private(set) var trackStartedAt: Date?
    /// How far the track has gone.
    var trackMeters: CLLocationDistance { odometer.meters }
    private var odometer = Track.Odometer()
    private(set) var lastKept: CLLocation?
    private(set) var keptCount = 0
    private(set) var diagnostic: String?

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private let db: AppDatabase
    @ObservationIgnored private let onKept: () -> Void
    @ObservationIgnored private var running = false

    init(db: AppDatabase, onKept: @escaping () -> Void) {
        self.db = db
        self.onKept = onKept
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        super.init()
        lastKept = try? db.writer.read { db in
            try LocationPoint.order(LocationPoint.Columns.ts.desc).fetchOne(db)
        }.map {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon),
                       altitude: $0.altitude ?? 0, horizontalAccuracy: $0.hAccuracy ?? 0,
                       verticalAccuracy: -1, timestamp: $0.ts)
        }

        manager.delegate = self
        resumeTrack()
        applyProfile()
    }

    /// Breadcrumbs: 10 m fixes, paused by iOS when still, no indicator. A track: the best
    /// fixes there are, every one of them, never paused, with the indicator.
    private func applyProfile() {
        let tracking = activeTrackID != nil
        manager.desiredAccuracy = tracking ? kCLLocationAccuracyBest : kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = tracking ? kCLDistanceFilterNone : 10
        manager.activityType = tracking ? .fitness : .other
        manager.pausesLocationUpdatesAutomatically = !tracking
        manager.showsBackgroundLocationIndicator = tracking
    }

    // MARK: Tracks

    /// Starts recording points for the track `id` (a capture of kind `Track.kind`).
    func beginTrack(id: String, at date: Date = Date()) {
        activeTrackID = id
        trackStartedAt = date
        odometer = Track.Odometer()
        UserDefaults.standard.set(id, forKey: Self.trackKey)
        applyProfile()
        start()
    }

    /// Back to ordinary breadcrumbs. Returns the track's length in metres.
    @discardableResult
    func endTrack() -> CLLocationDistance {
        let meters = odometer.meters
        activeTrackID = nil
        trackStartedAt = nil
        UserDefaults.standard.removeObject(forKey: Self.trackKey)
        applyProfile()
        if !enabled { stop() }
        return meters
    }

    /// A track left recording when the app last stopped (killed, crashed, rebooted): carry on with it.
    private func resumeTrack() {
        guard let id = UserDefaults.standard.string(forKey: Self.trackKey) else { return }
        let found = try? db.writer.read { db in
            (try Capture.fetchOne(db, key: id), try Track.points(db, id: id))
        }
        guard let track = found?.0, track.isRecordingTrack, track.deletion == nil else {
            UserDefaults.standard.removeObject(forKey: Self.trackKey)
            return
        }
        activeTrackID = id
        trackStartedAt = track.createdAt
        for p in found?.1 ?? [] {
            odometer.add(CLLocation(latitude: p.lat, longitude: p.lon), accuracy: p.hAccuracy ?? 0)
        }
    }

    func start() {
        guard enabled || activeTrackID != nil, !running else { return }
        running = true
        if manager.authorizationStatus == .notDetermined || manager.authorizationStatus == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
        updateDiagnostic()
        // Background updates are only allowed with the `location` background mode (Info.plist).
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoringVisits()
    }

    func stop() {
        running = false
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
        manager.allowsBackgroundLocationUpdates = false
    }

    /// Most recent breadcrumb, if it's fresh enough to stand in for a capture's location.
    func recentFix(maxAge: TimeInterval = 600) -> LocationPoint? {
        try? db.writer.read { db in
            try LocationPoint
                .filter(LocationPoint.Columns.ts > Date().addingTimeInterval(-maxAge))
                .order(LocationPoint.Columns.ts.desc).fetchOne(db)
        }
    }

    /// The breadcrumb closest to `date`, within `window` either side.
    func fix(near date: Date, window: TimeInterval = 600) -> LocationPoint? {
        try? db.writer.read { db in
            let before = try LocationPoint
                .filter(LocationPoint.Columns.ts <= date && LocationPoint.Columns.ts >= date.addingTimeInterval(-window))
                .order(LocationPoint.Columns.ts.desc).fetchOne(db)
            let after = try LocationPoint
                .filter(LocationPoint.Columns.ts > date && LocationPoint.Columns.ts <= date.addingTimeInterval(window))
                .order(LocationPoint.Columns.ts).fetchOne(db)
            return [before, after].compactMap { $0 }
                .min { abs($0.ts.timeIntervalSince(date)) < abs($1.ts.timeIntervalSince(date)) }
        }
    }

    // MARK: CLLocationManagerDelegate (delivered on the main run loop: manager made on main)

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            // A significant-change event while standard updates are paused: resume them.
            if running { self.manager.startUpdatingLocation() }
            for loc in locations { consider(loc) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let ts = visit.departureDate != .distantFuture ? visit.departureDate : visit.arrivalDate
        let coordinate = visit.coordinate, accuracy = visit.horizontalAccuracy
        MainActor.assumeIsolated {
            let loc = CLLocation(coordinate: coordinate, altitude: 0,
                                 horizontalAccuracy: accuracy, verticalAccuracy: -1,
                                 timestamp: ts == .distantPast ? Date() : ts)
            // A visit is a rough spot with a late timestamp: not a point on a track.
            if activeTrackID == nil { consider(loc, force: true) }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { updateDiagnostic() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            // kCLErrorLocationUnknown is transient; ignore it.
            if (error as? CLError)?.code != .locationUnknown {
                Log.event("location", "failed: \(String(reflecting: error))")
                diagnostic = message
            }
        }
    }

    // MARK: Thinning + persistence

    private func consider(_ loc: CLLocation, force: Bool = false) {
        let track = activeTrackID
        guard loc.horizontalAccuracy >= 0,
              loc.horizontalAccuracy <= (track == nil ? Self.maxAccuracy : Self.trackAccuracy) else { return }
        if track != nil {
            // In order (iOS can hand over an old fix first), and no more than one a second.
            if let last = lastKept {
                let dt = loc.timestamp.timeIntervalSince(last.timestamp)
                guard dt >= 1, loc.distance(from: last) >= Self.trackDistance || dt >= Self.trackInterval else { return }
            }
            if let started = trackStartedAt, loc.timestamp < started.addingTimeInterval(-5) { return }
        } else if !force, let last = lastKept,
           loc.distance(from: last) <= Self.minDistance,
           loc.timestamp.timeIntervalSince(last.timestamp) <= Self.minInterval {
            return
        }

        let point = LocationPoint(
            id: newID(), ts: loc.timestamp,
            lat: loc.coordinate.latitude, lon: loc.coordinate.longitude,
            hAccuracy: loc.horizontalAccuracy,
            altitude: loc.verticalAccuracy >= 0 ? loc.altitude : nil,
            speed: loc.speed >= 0 ? loc.speed : nil,
            course: loc.course >= 0 ? loc.course : nil,
            synced: false, trackId: track)
        do {
            try db.writer.write { try point.insert($0) }
            if track != nil { odometer.add(loc, accuracy: loc.horizontalAccuracy) }
            if loc.timestamp >= (lastKept?.timestamp ?? .distantPast) { lastKept = loc }
            keptCount += 1
            onKept()
        } catch {
            Log.error("location", "couldn't save point", error)
            diagnostic = "Couldn't save point: \(error.localizedDescription)"
        }
    }

    private func updateDiagnostic() {
        switch manager.authorizationStatus {
        case .denied, .restricted: diagnostic = "Location access denied"
        case .authorizedWhenInUse: diagnostic = "Set location to “Always” for background breadcrumbs"
        case .authorizedAlways:
            diagnostic = manager.accuracyAuthorization == .reducedAccuracy ? "Precise location is off" : nil
        default: diagnostic = nil
        }
    }
}
