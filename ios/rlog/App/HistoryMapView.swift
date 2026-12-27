import CoreLocation
import GRDB
import MapKit
import SwiftUI

enum HistoryMode: String { case list, map }

/// LIST | MAP segmented switch, bottom-right on both History modes.
struct HistoryModeSwitch: View {
    @Binding var mode: HistoryMode

    var body: some View {
        HStack(spacing: 0) {
            segment("LIST", .list)
            segment("MAP", .map)
        }
        .frame(height: 44)
        .background(Theme.bg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: 1.5))
    }

    private func segment(_ title: String, _ value: HistoryMode) -> some View {
        let on = mode == value
        return Button { mode = value } label: {
            Text(title)
                .font(Theme.font(11, .medium)).tracking(1.3)
                .foregroundStyle(on ? Theme.onSolid : Theme.fg)
                .padding(.horizontal, 14)
                .frame(maxHeight: .infinity)
                .background(on ? Theme.solid : .clear)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// One day on a map: the breadcrumb track plus every log that has a location.
/// Pins pick the log shown in the card; the arrows step between days that have data.
struct HistoryMapView: View {
    @Binding var mode: HistoryMode
    @Environment(AppModel.self) private var model
    /// Days with a track or a located log, newest first. Always includes today.
    @State private var days: [Date] = [Calendar.current.startOfDay(for: Date())]
    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var data = MapDay()
    @State private var selectedID: String?
    @State private var camera: MapCameraPosition = .automatic

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            BackLink()
            HStack(alignment: .lastTextBaseline) {
                PageTitle(text: "History")
                Spacer()
                Text(stats).label()
            }
            map
            // Fixed height (three lines of preview) so the map doesn't resize between logs.
            if let selected {
                NavigationLink(value: HomeView.Route.capture(selected.id)) {
                    HistoryRow(summary: selected, isToday: Calendar.current.isDateInToday(day), lineLimit: 3, reservesSpace: true, showsPhotos: false)
                }
                .buttonStyle(.plain)
                .disabled(selected.capture.status != .done)
            } else {
                HistoryRow(summary: CaptureSummary(capture: Capture(id: "", createdAt: day, updatedAt: day, status: .done), attachments: []),
                           isToday: false, lineLimit: 3, reservesSpace: true, showsPhotos: false)
                    .hidden()
            }
            bottomBar
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            let observation = ValueObservation.tracking { db in try MapDay.days(db) }
            do {
                for try await value in observation.values(in: model.db.writer) { days = value }
            } catch {
                model.show(error)
            }
        }
        .task(id: day) {
            let day = day
            let observation = ValueObservation.tracking { db in try MapDay.fetch(db, for: day) }
            var first = true
            do {
                // Newest only: a track adds a point a second, and the map needn't redraw that often.
                for try await value in observation.values(in: model.db.writer, bufferingPolicy: .bufferingNewest(1)) {
                    data = value
                    // Frame the day once when it opens; later updates (new breadcrumbs) leave the camera alone.
                    if first { first = false; frame() }
                    if model.tracker.activeTrackID != nil { try await Task.sleep(for: .seconds(3)) }
                }
            } catch {
                model.show(error)
            }
        }
    }

    // MARK: Map

    private var map: some View {
        // Until the new day's fetch lands, draw nothing rather than the previous day's track.
        let shown = data.day == day ? data : MapDay()
        let segments = shown.segments
        let isToday = Calendar.current.isDateInToday(day)
        return Map(position: $camera) {
            ForEach(segments) { segment in
                MapPolyline(coordinates: segment.coords)
                    .stroke(Theme.fg, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
            if let start = segments.first?.coords.first {
                Annotation("Start", coordinate: start, anchor: .center) {
                    Circle().fill(Theme.surface).frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(Theme.fg, lineWidth: 2))
                }
                .annotationTitles(.hidden)
            }
            if let end = segments.last?.coords.last {
                Annotation(isToday ? "Now" : "End", coordinate: end, anchor: .center) {
                    ZStack {
                        if isToday { Circle().fill(Theme.fg.opacity(0.15)).frame(width: 22, height: 22) }
                        Circle().fill(Theme.fg).frame(width: 10, height: 10)
                    }
                }
                .annotationTitles(.hidden)
            }
            ForEach(Array(shown.logs.enumerated()), id: \.element.id) { i, log in
                if let coord = log.coordinate {
                    Annotation("Log \(i + 1)", coordinate: coord, anchor: .center) {
                        pin(i + 1, selected: log.id == selected?.id) { selectedID = log.id }
                    }
                    .annotationTitles(.hidden)
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
        .overlay {
            if segments.isEmpty && shown.logs.isEmpty {
                Text("NOTHING RECORDED").label()
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Theme.bg, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.fg.opacity(0.25), lineWidth: 1.5))
        .frame(maxHeight: .infinity)
    }

    private func pin(_ n: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        let size: CGFloat = selected ? 30 : 22
        return Button(action: action) {
            Text("\(n)")
                .font(Theme.font(selected ? 13 : 11, .bold))
                .foregroundStyle(Theme.ink)
                .frame(width: size, height: size)
                .background(Theme.pink, in: RoundedRectangle(cornerRadius: selected ? 8 : 6))
                .overlay(RoundedRectangle(cornerRadius: selected ? 8 : 6)
                    .strokeBorder(selected ? Theme.fg : Theme.fg.opacity(0.6), lineWidth: selected ? 2 : 1.5))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .zIndex(selected ? 1 : 0)
    }

    /// Fits the track and pins with some margin, never closer than a few blocks;
    /// an empty day centres on the last known fix instead.
    private func frame() {
        if let region = data.region {
            camera = .region(region)
        } else if let here = model.tracker.lastKept?.coordinate {
            camera = .region(MKCoordinateRegion(center: here, latitudinalMeters: 1500, longitudinalMeters: 1500))
        }
    }

    // MARK: Day controls

    private var bottomBar: some View {
        HStack(spacing: 8) {
            dayButton("‹", label: "Previous day", to: older)
            Text(dayLabel)
                .font(Theme.font(11, .medium)).tracking(1.3)
                .frame(maxWidth: .infinity)
            dayButton("›", label: "Next day", to: newer)
            HistoryModeSwitch(mode: $mode).padding(.leading, 8)
        }
        .frame(height: 44)
    }

    private func dayButton(_ glyph: String, label: String, to target: Date?) -> some View {
        Button {
            if let target { day = target; selectedID = nil }
        } label: {
            Text(glyph).font(Theme.font(16)).frame(width: 44, height: 44)
        }
        .buttonStyle(OutlineButtonStyle(radius: 10))
        .disabled(target == nil)
        .opacity(target == nil ? 0.3 : 1)
        .accessibilityLabel(label)
    }

    private var older: Date? { days.first { $0 < day } }
    private var newer: Date? { days.last { $0 > day } }

    private var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "TODAY" }
        if cal.isDateInYesterday(day) { return "YESTERDAY" }
        let sameYear = cal.isDate(day, equalTo: Date(), toGranularity: .year)
        let style: Date.FormatStyle = sameYear ? .dateTime.month(.abbreviated).day()
                                               : .dateTime.month(.abbreviated).day().year()
        return day.formatted(style).uppercased()
    }

    private var stats: String {
        var parts: [String] = []
        let miles = data.meters / 1609.344
        if miles >= 0.05 { parts.append(String(format: "%.1f MI", miles)) }
        if !data.logs.isEmpty { parts.append("\(data.logs.count) LOG\(data.logs.count == 1 ? "" : "S")") }
        return parts.joined(separator: " · ")
    }

    /// The picked log, else the day's latest.
    private var selected: CaptureSummary? {
        guard data.day == day else { return nil }
        return data.logs.first { $0.id == selectedID } ?? data.logs.last
    }
}
