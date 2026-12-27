import GRDB
import SwiftUI
import UIKit

/// Capture-first home: status header, today's dial, and the big + within thumb reach.
/// Above the +, shortcuts to today’s note, typing and pasting.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var day = DayActivity()
    @State private var path: [Route] = []

    enum Route: Hashable {
        case history, notes, note(NoteTarget), search, settings, capture(String), ask(AskStart)
        /// Browsing history, opened on a search for these words.
        case browsing(String)

        static func entry(_ capture: Capture) -> Self {
            capture.noteTarget.map(Self.note) ?? .capture(capture.id)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 16) {
                StatusHeader { path.append(Route.settings) }
                Spacer(minLength: 0)
                DayDial(day: day)
                Text("What do you want to remember?")
                    .font(Theme.font(22, .medium))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                    .padding(.top, 10)
                Spacer(minLength: 0)
                controls
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .foregroundStyle(Theme.fg)
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .history: HistoryView()
                case .notes:
                    NotesList(db: model.db, selection: nil) { path.append(.note($0)) }
                        .navigationTitle("Notes").navigationBarTitleDisplayMode(.inline)
                case .note(let target):
                    NotebookEditor(db: model.db, target: target, sync: model.sync, syncStatus: model.syncStatus,
                                   openNote: { path.append(.note($0)) }, openCapture: { path.append(.capture($0)) },
                                   onDeleted: { if !path.isEmpty { path.removeLast() } })
                        .navigationBarTitleDisplayMode(.inline)
                case .search: SearchView()
                case .settings: SettingsView()
                case .capture(let id): CaptureDetailView(captureID: id)
                case .ask(let start): AskView(start: start)
                case .browsing(let query): BrowsingView(query: query)
                }
            }
        }
        .alert("Error", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.lastError ?? "")
        }
        // The Search quick action, which can arrive before this view exists.
        .onChange(of: model.wantsSearch, initial: true) { _, wants in
            guard wants else { return }
            model.wantsSearch = false
            path = [.search]
        }
        .onChange(of: model.openNote, initial: true) { _, target in
            guard let target else { return }
            model.openNote = nil
            if path.last != .note(target) { path = [.note(target)] }
        }
        .onChange(of: model.openConvo, initial: true) { _, id in
            guard let id else { return }
            model.openConvo = nil
            path = [.search, .ask(.conversation(id: id))]
        }
        .onChange(of: model.pendingAsk, initial: true) { _, question in
            guard let question else { return }
            model.pendingAsk = nil
            path = [.search, .ask(.question(question))]
        }
        #if DEBUG
        // Screenshot hook: `-rlogScreen notes|today|history|search|browsing|settings|capture|detail|ask|track` as a launch argument
        // (`track` starts a track, as tapping the coordinates does; `trackstop` ends it)
        // (`ask` takes its question from `-rlogQuery`; `convo` opens conversation `-rlogConvo`).
        .onAppear {
            switch UserDefaults.standard.string(forKey: "rlogScreen") {
            case "notes": path = [.notes]
            case "today": path = [.note(.today())]
            case "history": path = [.history]
            case "search": path = [.search]
            case "settings": path = [.settings]
            case "browsing": path = [.search, .browsing(UserDefaults.standard.string(forKey: "rlogQuery") ?? "")]
            case "ask": path = [.search, .ask(.question(UserDefaults.standard.string(forKey: "rlogQuery") ?? "what tools have I noted?"))]
            case "convo":
                if let id = UserDefaults.standard.string(forKey: "rlogConvo") { path = [.search, .ask(.conversation(id: id))] }
            case "track": if model.tracker.activeTrackID == nil { model.startTrack() }
            case "trackstop": model.stopTrack()
            case "capture": Task { await model.startCapture(withAudio: false, text: UserDefaults.standard.string(forKey: "rlogQuery")) }
            case "detail":
                if let id = try? model.db.writer.read({ try String.fetchOne($0, sql: "SELECT id FROM captures WHERE kind IS NOT 'note' ORDER BY created_at DESC") }) {
                    path = [.history, .capture(id)]
                }
            default: break
            }
        }
        #endif
        .task {
            let observation = ValueObservation.tracking { db in try DayActivity.fetch(db, for: Date()) }
            do {
                for try await value in observation.values(in: model.db.writer) { day = value }
            } catch {
                model.show(error)
            }
        }
    }

    /// Navigation on the left, shortcuts above the recording button on the right.
    private var controls: some View {
        GeometryReader { geo in
            let gap: CGFloat = 10
            HStack(spacing: gap) {
                VStack(spacing: gap) {
                    navButton("HISTORY", .history)
                    navButton("NOTES", .notes)
                    navButton("SEARCH", .search)
                }
                .frame(width: (geo.size.width - gap) * 0.4)

                VStack(spacing: gap) {
                    HStack(spacing: 8) {
                        startTile(label: "Today’s daily note") {
                            path.append(.note(.today()))
                        } icon: { Image(systemName: "calendar").font(.title3) }
                        startTile(label: "New capture, typing first") {
                            Task { await model.startCapture(withAudio: false, focus: .note) }
                        } icon: { PixelIcon.lines }
                        startTile(label: "New capture from the clipboard") {
                            model.startCaptureFromClipboard()
                        } icon: { PixelIcon.clipboard }
                    }
                    .frame(height: 60)

                    Button {
                        Task { await model.startCapture(withAudio: true) }
                    } label: {
                        Text("+")
                            .font(Theme.font(96, .ultraLight))
                            .foregroundStyle(Theme.onSolid)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Theme.solid, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .accessibilityLabel("New capture")
                }
            }
        }
        .frame(height: 232)
    }

    private func startTile(label: String, action: @escaping () -> Void,
                           @ViewBuilder icon: () -> some View) -> some View {
        Button(action: action) {
            icon()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(OutlineButtonStyle())
        .accessibilityLabel(label)
    }

    private func navButton(_ title: String, _ route: Route) -> some View {
        Button { path.append(route) } label: {
            Text(title)
                .font(Theme.font(15, .medium))
                .tracking(0.6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(OutlineButtonStyle())
    }
}

// MARK: - Day dial

/// Today in 72 twenty-minute ticks: pink and long where there's a capture. Breadcrumbs
/// aren't on it: they're recorded all day whatever happens, so they say nothing here.
nonisolated struct DayActivity: Equatable, Sendable {
    static let bins = 72
    var captures = Set<Int>()
    var captureCount = 0

    static func bin(_ date: Date, from start: Date) -> Int {
        min(bins - 1, max(0, Int(date.timeIntervalSince(start) / (24 * 3600 / Double(bins)))))
    }

    static func fetch(_ db: Database, for day: Date) throws -> DayActivity {
        let start = Calendar.current.startOfDay(for: day)
        let end = start.addingTimeInterval(24 * 3600)
        var result = DayActivity()
        let captures = try Date.fetchAll(db, sql: """
            SELECT created_at FROM captures WHERE kind IS NOT 'note' AND created_at >= ? AND created_at < ?
              AND (deletion IS NULL OR deletion != 'everywhere')
            """,
                                         arguments: [start, end])
        result.captures = Set(captures.map { bin($0, from: start) })
        result.captureCount = captures.count
        return result
    }
}

struct DayDial: View {
    let day: DayActivity
    private let size: CGFloat = 250
    private let inner: CGFloat = 64

    var body: some View {
        TimelineView(.everyMinute) { ctx in
            let now = DayActivity.bin(ctx.date, from: Calendar.current.startOfDay(for: ctx.date))
            ZStack {
                Canvas { gc, canvas in
                    let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                    for i in 0..<DayActivity.bins {
                        let isCapture = day.captures.contains(i)
                        let future = i > now
                        let len: CGFloat = isCapture ? 52 : 7
                        let color: GraphicsContext.Shading =
                            isCapture ? .color(Theme.pink) : .color(Theme.fg.opacity(future ? 0.18 : 1))
                        // 0 at top, clockwise.
                        let angle = Double(i) / Double(DayActivity.bins) * 2 * .pi - .pi / 2
                        let dir = CGPoint(x: cos(angle), y: sin(angle))
                        let a = CGPoint(x: center.x + dir.x * inner, y: center.y + dir.y * inner)
                        let b = CGPoint(x: center.x + dir.x * (inner + len), y: center.y + dir.y * (inner + len))
                        var line = Path()
                        line.move(to: a)
                        line.addLine(to: b)
                        gc.stroke(line, with: color, lineWidth: isCapture ? 2 : 1.5)
                        if isCapture {
                            let r: CGFloat = 3
                            gc.fill(Path(ellipseIn: CGRect(x: b.x - r, y: b.y - r, width: 2 * r, height: 2 * r)), with: color)
                        }
                    }
                }
                Circle()
                    .strokeBorder(Theme.fg.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: 120, height: 120)
                VStack(spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        let parts = ctx.date.clock.split(separator: " ")
                        Text(parts.first ?? "").font(Theme.font(28, .light)).tracking(-0.5)
                        Text(parts.last ?? "").font(Theme.font(12)).tracking(0.7)
                    }
                    Text("\(day.captureCount) LOG\(day.captureCount == 1 ? "" : "S")").label()
                }
            }
            .frame(width: size, height: size)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Today: \(day.captureCount) captures")
    }
}
