import GRDB
import MapKit
import SwiftUI

/// One day on a map, filling the middle column: the breadcrumb track and every located
/// capture as a numbered pin. Clicking a pin shows that capture in the detail column.
/// The bar steps between days that have something (⇧⌘[ and ⇧⌘]); the date opens a calendar.
struct MacMapView: View {
    @Binding var day: Date
    @Binding var selection: String?
    /// Off where something else picks the day (Review): no day bar, and no capture picked on arrival.
    var controls = true
    /// A capture to light up as if picked, while the pointer is over it somewhere else.
    var highlight: String?
    /// A defaults key to keep the view under, so the day comes back where it was left after
    /// a restart. Kept for one day at a time; another day starts framed as usual.
    var remember: String?
    @Environment(MacModel.self) private var model
    /// Days with a track or a located capture, newest first. Always includes today.
    @State private var days: [Date] = [Calendar.current.startOfDay(for: Date())]
    @State private var data = MapDay()
    @State private var camera: MapCameraPosition = .automatic
    @State private var picking = false

    var body: some View {
        // Until the new day's fetch lands, draw nothing rather than the previous day's track.
        let shown = data.day == day ? data : MapDay()
        let segments = shown.segments
        let isToday = Calendar.current.isDateInToday(day)
        Map(position: $camera) {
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
                        pin(i + 1, log, selected: log.id == selection || log.id == highlight)
                    }
                    .annotationTitles(.hidden)
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
        .mapControls {
            MapZoomStepper()
            MapCompass()
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            guard let remember, data.day == day else { return }
            let r = context.region
            UserDefaults.standard.set([day.timeIntervalSinceReferenceDate, r.center.latitude, r.center.longitude,
                                       r.span.latitudeDelta, r.span.longitudeDelta], forKey: remember)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if controls { bar(shown) } }
        .overlay {
            if data.day == day, segments.isEmpty, shown.logs.isEmpty {
                Text("NOTHING RECORDED").chip()
            }
        }
        .task {
            let observation = ValueObservation.tracking(regions: MapDay.observed) { db in try MapDay.days(db) }.removeDuplicates()
            do {
                for try await value in observation.values(in: model.db.writer) { days = value }
            } catch {
                model.lastError = error.localizedDescription
            }
        }
        .task(id: day) {
            let day = day
            let observation = ValueObservation.tracking(regions: MapDay.observed) { db in try MapDay.fetch(db, for: day) }.removeDuplicates()
            var first = true, framed = false
            do {
                for try await value in observation.values(in: model.db.writer) {
                    data = value
                    if first, let remember, let kept = UserDefaults.standard.array(forKey: remember) as? [Double],
                       kept.count == 5, kept[0] == day.timeIntervalSinceReferenceDate {
                        framed = true
                        camera = .region(MKCoordinateRegion(
                            center: CLLocationCoordinate2D(latitude: kept[1], longitude: kept[2]),
                            span: MKCoordinateSpan(latitudeDelta: kept[3], longitudeDelta: kept[4])))
                    }
                    // Frame the day once, when there's something to frame (breadcrumbs can arrive
                    // with the first sync); later updates leave the camera alone.
                    if !framed, let region = value.region {
                        framed = true
                        camera = .region(region)
                    } else if first, value.region == nil, camera == .automatic {
                        // An empty day, and the map has been nowhere yet: go to the last known fix.
                        if let here = try? await model.db.writer.read(MapDay.lastFix) {
                            camera = .region(MKCoordinateRegion(center: here, latitudinalMeters: 1500, longitudinalMeters: 1500))
                        }
                    }
                    // Like the phone: the day opens on its latest capture.
                    if controls, first, !value.logs.contains(where: { $0.id == selection }) { selection = value.logs.last?.id }
                    first = false
                }
            } catch {
                model.lastError = error.localizedDescription
            }
        }
    }

    private func pin(_ n: Int, _ log: CaptureSummary, selected: Bool) -> some View {
        let size: CGFloat = selected ? 30 : 22
        let preview = (log.capture.text?.nilIfBlank ?? log.capture.transcript?.nilIfBlank).map { " · " + $0.prefix(80) } ?? ""
        return Button { selection = log.id } label: {
            Text("\(n)")
                .font(Theme.font(selected ? 13 : 11, .bold))
                .foregroundStyle(Theme.ink)
                .frame(width: size, height: size)
                .background(Theme.pink, in: RoundedRectangle(cornerRadius: selected ? 8 : 6))
                .overlay(RoundedRectangle(cornerRadius: selected ? 8 : 6)
                    .strokeBorder(selected ? Theme.fg : Theme.fg.opacity(0.6), lineWidth: selected ? 2 : 1.5))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(log.capture.createdAt.clock + preview)
        .zIndex(selected ? 1 : 0)
    }

    // MARK: Day controls

    private func bar(_ shown: MapDay) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                stepButton("‹", "Previous day (⇧⌘[)", to: older).keyboardShortcut("[", modifiers: [.command, .shift])
                Button { picking = true } label: {
                    Text(dayLabel)
                        .font(Theme.font(11, .medium)).tracking(1.3)
                        .frame(minWidth: 132, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Pick a date")
                .popover(isPresented: $picking, arrowEdge: .top) { calendar }
                stepButton("›", "Next day (⇧⌘])", to: newer).keyboardShortcut("]", modifiers: [.command, .shift])
            }
            .frame(height: 32)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: 1.5))
            if !Calendar.current.isDateInToday(day) {
                Button { go(to: Date()) } label: {
                    Text("TODAY").font(Theme.font(11, .medium)).tracking(1.3)
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(Theme.bg, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: 1.5))
                }
                .buttonStyle(.plain)
            }
            Spacer()
            let stats = stats(shown)
            if !stats.isEmpty { Text(stats).chip() }
        }
        .foregroundStyle(Theme.fg)
        .padding(12)
    }

    private func stepButton(_ glyph: String, _ help: String, to target: Date?) -> some View {
        Button { if let target { go(to: target) } } label: {
            Text(glyph).font(Theme.font(15)).frame(width: 34).frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .opacity(target == nil ? 0.3 : 1)
        .help(help)
    }

    private var calendar: some View {
        DatePicker("", selection: Binding(get: { day }, set: { go(to: $0); picking = false }),
                   in: ...Date(), displayedComponents: .date)
            .datePickerStyle(.graphical)
            .labelsHidden()
            .padding(12)
    }

    private func go(to date: Date) {
        let target = Calendar.current.startOfDay(for: date)
        guard target != day else { return }
        selection = nil
        day = target
    }

    private var older: Date? { days.first { $0 < day } }
    private var newer: Date? { days.last { $0 > day } }

    private var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(day) || cal.isDateInYesterday(day) || cal.isDate(day, equalTo: Date(), toGranularity: .year) {
            return day.dayLabel
        }
        return day.formatted(.dateTime.month(.abbreviated).day().year()).uppercased()
    }

    private func stats(_ shown: MapDay) -> String {
        var parts: [String] = []
        let miles = shown.meters / 1609.344
        if miles >= 0.05 { parts.append(String(format: "%.1f MI", miles)) }
        if !shown.logs.isEmpty { parts.append("\(shown.logs.count) LOG\(shown.logs.count == 1 ? "" : "S")") }
        return parts.joined(separator: " · ")
    }
}

private extension Text {
    /// A small paper label that stays readable over the map.
    func chip() -> some View {
        font(Theme.font(10, .medium)).tracking(1.3).foregroundStyle(Theme.fg)
            .padding(.horizontal, 10).frame(height: 32)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg.opacity(0.25), lineWidth: 1.5))
    }
}

private extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
