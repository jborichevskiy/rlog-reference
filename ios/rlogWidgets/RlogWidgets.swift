import SwiftUI
import WidgetKit

@main
struct RlogWidgets: WidgetBundle {
    var body: some Widget {
        RecentNotesWidget()
        CaptureBarWidget()
    }
}

// MARK: - Recent notes (large)

struct RecentNotesEntry: TimelineEntry {
    let date: Date
    let notes: [RecentNotes.Item]
}

struct RecentNotesProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecentNotesEntry {
        RecentNotesEntry(date: .now, notes: [])
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (RecentNotesEntry) -> Void) {
        completion(RecentNotesEntry(date: .now, notes: RecentNotes.read()))
    }

    /// The app reloads the widget when notes change. The second entry is only there so
    /// "2:41 PM" turns into "YESTERDAY" at midnight.
    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<RecentNotesEntry>) -> Void) {
        let notes = RecentNotes.read()
        let now = Date()
        let midnight = Calendar.current.startOfDay(for: now.addingTimeInterval(86_400))
        completion(Timeline(entries: [RecentNotesEntry(date: now, notes: notes), RecentNotesEntry(date: midnight, notes: notes)],
                            policy: .after(midnight.addingTimeInterval(60))))
    }
}

struct RecentNotesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RecentNotes", provider: RecentNotesProvider()) { entry in
            RecentNotesView(entry: entry).containerBackground(Theme.bg, for: .widget)
        }
        .configurationDisplayName("Recent Notes")
        .description("The notes you edited last, and a button to start a capture.")
        .supportedFamilies([.systemLarge])
    }
}

struct RecentNotesView: View {
    let entry: RecentNotesEntry

    var body: some View {
        VStack(spacing: 0) {
            if entry.notes.isEmpty {
                Text("NO NOTES YET").label().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForEach(entry.notes.prefix(RecentNotes.limit)) { note in
                    Link(destination: WidgetLink.note(id: note.id, day: note.day)) {
                        HStack(spacing: 12) {
                            Text(note.name).font(Theme.font(13, .medium)).foregroundStyle(Theme.fg)
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            Text(Self.when(note.updatedAt, now: entry.date)).label().lineLimit(1)
                        }
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    Rectangle().fill(Theme.fg.opacity(0.14)).frame(height: 1)
                }
                // Fewer notes than rows: keep the ones there are at the top, at their usual height.
                ForEach(0..<max(0, RecentNotes.limit - entry.notes.count), id: \.self) { _ in
                    Color.clear.frame(maxHeight: .infinity).padding(.bottom, 1)
                }
            }
            HStack {
                Text("RECENT NOTES").label()
                Spacer()
                Link(destination: WidgetLink.capture(.voice)) {
                    CaptureLabel(icon: .waveform, title: "CAPTURE", filled: true, stacked: false)
                        .frame(width: 124, height: 44)
                }
            }
            .padding(.top, 8)
        }
    }

    /// "2:41 PM" today, "YESTERDAY", a weekday within the week, then "DEC 18".
    static func when(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return date.clock
        case 1: return "YESTERDAY"
        case 2...6: return date.formatted(.dateTime.weekday(.abbreviated)).uppercased()
        default: return date.formatted(.dateTime.month(.abbreviated).day()).uppercased()
        }
    }
}

// MARK: - Capture bar (medium)

struct CaptureBarEntry: TimelineEntry {
    let date: Date
}

struct CaptureBarProvider: TimelineProvider {
    func placeholder(in context: Context) -> CaptureBarEntry { CaptureBarEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (CaptureBarEntry) -> Void) {
        completion(CaptureBarEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<CaptureBarEntry>) -> Void) {
        completion(Timeline(entries: [CaptureBarEntry(date: .now)], policy: .never))
    }
}

struct CaptureBarWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CaptureBar", provider: CaptureBarProvider()) { _ in
            CaptureBarView().containerBackground(Theme.bg, for: .widget)
        }
        .configurationDisplayName("Capture")
        .description("Start a capture by voice, photo, typing or from the clipboard.")
        .supportedFamilies([.systemMedium])
    }
}

struct CaptureBarView: View {
    var body: some View {
        HStack(spacing: 8) {
            Link(destination: WidgetLink.capture(.voice)) {
                CaptureLabel(icon: .waveform, title: "VOICE", filled: true)
            }
            Link(destination: WidgetLink.capture(.photo)) {
                CaptureLabel(icon: .camera, title: "PHOTO")
            }
            Link(destination: WidgetLink.capture(.text)) {
                CaptureLabel(icon: .lines, title: "TEXT")
            }
            Link(destination: WidgetLink.capture(.paste)) {
                CaptureLabel(icon: .clipboard, title: "PASTE")
            }
        }
    }
}

/// One capture button: icon and name, filled for the main one and outlined for the rest.
struct CaptureLabel: View {
    let icon: PixelIcon
    let title: String
    var filled = false
    /// Icon above the name (the tall buttons of the bar) or beside it.
    var stacked = true
    /// Tinted and clear Home Screens keep only each view's opacity, so a filled button
    /// would lose its lettering there. It is drawn outlined instead.
    @Environment(\.widgetRenderingMode) private var rendering

    var body: some View {
        let solid = filled && rendering == .fullColor
        let name = Text(title).font(Theme.font(11, .bold)).tracking(1.3).lineLimit(1).minimumScaleFactor(0.8)
        Group {
            if stacked {
                VStack(alignment: .leading) {
                    icon
                    Spacer(minLength: 0)
                    name
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 8) { icon; name }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(solid ? Theme.onSolid : Theme.fg)
        .background {
            if solid {
                RoundedRectangle(cornerRadius: 12).fill(Theme.solid)
            } else {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.fg, lineWidth: filled ? 2.5 : 1.5)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.capitalized)
    }
}

#Preview(as: .systemLarge) {
    RecentNotesWidget()
} timeline: {
    RecentNotesEntry(date: .now, notes: [
        .init(id: "1", name: "2026-12-23", day: "2026-12-23", updatedAt: .now.addingTimeInterval(-600)),
        .init(id: "2", name: "Widget ideas", day: nil, updatedAt: .now.addingTimeInterval(-3_000)),
        .init(id: "3", name: "Lisbon in March", day: nil, updatedAt: .now.addingTimeInterval(-90_000)),
        .init(id: "4", name: "Bike fit numbers", day: nil, updatedAt: .now.addingTimeInterval(-200_000)),
    ])
}

#Preview(as: .systemMedium) {
    CaptureBarWidget()
} timeline: {
    CaptureBarEntry(date: .now)
}
