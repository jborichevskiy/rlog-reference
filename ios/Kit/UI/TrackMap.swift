import CoreLocation
import GRDB
import MapKit
import SwiftUI

/// A track's path, with its start and end and a pink mark for each log made along the way.
/// While the track is recording the path is read again every few seconds.
struct TrackMap: View {
    let track: Capture
    var db = AppDatabase.shared

    @State private var path: [CLLocationCoordinate2D] = []
    @State private var logs: [CLLocationCoordinate2D] = []
    @State private var camera: MapCameraPosition = .automatic

    /// More points than this are thinned for drawing; the path keeps its shape.
    private static let drawn = 4000

    var body: some View {
        Map(position: $camera) {
            if path.count > 1 {
                MapPolyline(coordinates: path)
                    .stroke(Theme.fg, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
            if let start = path.first ?? fallback {
                Annotation("Start", coordinate: start, anchor: .center) {
                    Circle().fill(Theme.surface).frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(Theme.fg, lineWidth: 2))
                }
                .annotationTitles(.hidden)
            }
            if path.count > 1, let end = path.last {
                Annotation(track.isRecordingTrack ? "Now" : "End", coordinate: end, anchor: .center) {
                    ZStack {
                        if track.isRecordingTrack { Circle().fill(Theme.fg.opacity(0.15)).frame(width: 22, height: 22) }
                        Circle().fill(Theme.fg).frame(width: 10, height: 10)
                    }
                }
                .annotationTitles(.hidden)
            }
            ForEach(Array(logs.enumerated()), id: \.offset) { _, coord in
                Annotation("Log", coordinate: coord, anchor: .center) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.pink).frame(width: 10, height: 10)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.fg.opacity(0.6), lineWidth: 1.5))
                }
                .annotationTitles(.hidden)
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
        .task(id: track.endedAt) {
            while !Task.isCancelled {
                await load()
                // A finished track only changes while its points are still arriving (on the Mac).
                if !track.isRecordingTrack && !path.isEmpty { return }
                try? await Task.sleep(for: .seconds(track.isRecordingTrack ? 5 : 15))
            }
        }
    }

    /// Where the track started, until its points are here.
    private var fallback: CLLocationCoordinate2D? {
        guard let lat = track.lat, let lon = track.lon else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private func load() async {
        let track = track
        let found = try? await db.writer.read { db in
            (try Track.points(db, id: track.id), try Track.logs(db, during: track))
        }
        guard let found else { return }
        let step = max(1, found.0.count / Self.drawn)
        var coords = stride(from: 0, to: found.0.count, by: step).map {
            CLLocationCoordinate2D(latitude: found.0[$0].lat, longitude: found.0[$0].lon)
        }
        if step > 1, let last = found.0.last { coords.append(CLLocationCoordinate2D(latitude: last.lat, longitude: last.lon)) }
        path = coords
        logs = found.1.compactMap { c in
            guard let lat = c.lat, let lon = c.lon else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
    }
}
