import GRDB
import SwiftUI

/// Sidebar (Captures, Notes, Map, Review, Ask, Browsing) · a list (captures by day, a day's map, or past
/// conversations) · the selected capture or conversation. Search covers every capture that isn't archived.
struct MainView: View {
    enum Section: Hashable { case inbox, notes, map, review, ask, library, browsing }

    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// `-rlogScreen map` opens on the map (for screenshots), like the phone's debug hook.
    @State private var section: Section = [
        "map": Section.map, "browsing": .browsing, "review": .review,
    ][UserDefaults.standard.string(forKey: "rlogScreen") ?? ""] ?? .inbox
    @State private var visit: APIClient.Visit?
    @State private var note: NoteTarget?
    @State private var dailyJump: UUID?
    private var focused: Bool { model.noteFocus == true }
    @State private var detailWidth: CGFloat = 0
    @State private var archived = false
    @State private var captureID: String?
    @State private var ask: AskSelection = .new
    /// The map's day and picked pin, kept here so they survive a visit to another section.
    @State private var mapDay = Calendar.current.startOfDay(for: Date())
    @State private var mapCaptureID: String?
    /// Review: the first day is kept between launches; the last is yesterday unless picked (nil).
    @AppStorage(ReviewRange.startKey) private var reviewStart = 0.0
    @State private var reviewEnd: Date? = Self.kept("review.end")
    @State private var reviewDay: Date? = Self.kept("review.day")
    @State private var reviewCaptureID: String?
    @State private var reviewNote = true
    @State private var searching = false
    /// Where the window has been and where Back came from, like a browser's history.
    @State private var behind: [Place] = []
    @State private var ahead: [Place] = []
    /// True while Back or Forward is moving the window, so that move isn't recorded as a new one.
    @State private var travelling = false
    @State private var lastMove = Date.distantPast
    @State private var importing = false
    /// The capture of the photo picked in the photo captions list.
    @State private var libraryCaptureID: String?
    @State private var query = ""
    @State private var columns = NavigationSplitViewVisibility.all
    /// Sections with nothing for the toolbar go without it, and reach the top of the window.
    private var barless: Bool { section == .review || section == .ask || section == .notes }
    /// With the sidebar closed, the window's buttons sit over the top left of this column.
    private var sidebarShown: Bool { columns == .all }
    /// Review's bar moves right of the window's buttons; the lists stay below them instead.
    private var contentToTop: Bool { barless && (sidebarShown || section == .review) }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
        } content: {
            Group {
                switch section {
                case .notes:
                    NotesList(db: model.db, selection: note, open: { note = $0 }, popOut: popOut)
                case .inbox:
                    CaptureList(archived: archived, query: query, selection: $captureID)
                        .toolbar {
                            Toggle("Archived", isOn: $archived).toggleStyle(.button)
                                .onChange(of: archived) { query = ""; captureID = nil }
                        }
                        .searchable(text: $query, placement: .toolbar, prompt: "Search")
                case .map:
                    MacMapView(day: $mapDay, selection: $mapCaptureID)
                case .review:
                    ReviewView(range: reviewRange, setStart: setReviewStart, setEnd: setReviewEnd,
                               day: reviewDayBinding, selection: $reviewCaptureID, noteShown: $reviewNote,
                               openNote: { openWindow(id: NoteWindow.id, value: $0) },
                               leading: sidebarShown ? 0 : 68)
                case .ask:
                    ConvoList(selection: $ask)
                case .library:
                    LibraryView(library: model.library, selection: $libraryCaptureID)
                case .browsing:
                    BrowsingView(selection: $visit)
                }
            }
            .ignoresSafeArea(.container, edges: contentToTop ? .top : [])
            .navigationSplitViewColumnWidth(min: 300, ideal: section == .review ? ReviewView.mapWidth + ReviewView.listWidth : 720, max: 1000)
        } detail: {
            Group {
                switch section {
                case .notes:
                    if note == nil {
                        placeholder("Choose a note or press ⌘N.")
                    } else {
                        Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                            detailWidth = $0
                        }
                    }
                case .inbox:
                    if let captureID {
                        MacCaptureDetail(captureID: captureID).id(captureID)
                    } else {
                        placeholder("Pick a capture, or press ⌘N for a new note.")
                    }
                case .map:
                    if let mapCaptureID {
                        MacCaptureDetail(captureID: mapCaptureID).id(mapCaptureID)
                    } else {
                        placeholder("Click a pin to see that capture.")
                    }
                case .review:
                    ReviewNotePane(name: reviewRange.weekName, shown: $reviewNote,
                                   openNote: { openWindow(id: NoteWindow.id, value: $0) }, openCapture: open)
                case .ask:
                    MacAskView(selection: $ask, onOpen: openSource).id(ask)
                case .library:
                    if let libraryCaptureID {
                        MacCaptureDetail(captureID: libraryCaptureID).id(libraryCaptureID)
                    } else {
                        placeholder("Click a photo to see its capture.")
                    }
                case .browsing:
                    if let visit {
                        VisitDetail(visit: visit)
                    } else {
                        placeholder("Pick a page. Double-click opens it.")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bg)
            .ignoresSafeArea(.container, edges: barless ? .top : [])
        }
        .toolbar(removing: .title)
        // Keep both the split and the native editor alive. On macOS a three-column
        // split can leave the list visible even when asked for detailOnly.
        .opacity(focused ? 0 : 1)
        .allowsHitTesting(!focused)
        .accessibilityHidden(focused)
        .overlay(alignment: .trailing) {
            if section == .notes, let note {
                NotebookEditor(db: model.db, target: note, sync: model.sync, syncStatus: model.syncStatus,
                               openNote: { self.note = $0 }, openCapture: open, textOnly: focused,
                               exitFocus: { model.noteFocus = false },
                               bodyFocusRequest: note.day == nil ? nil : dailyJump,
                               popOut: { popOut(note) }, onDeleted: { self.note = nil })
                    .id(note)
                    .frame(maxWidth: focused ? 760 : .infinity)
                    .padding(.vertical, focused ? 40 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(width: focused ? nil : detailWidth)
                    .background(Theme.bg.ignoresSafeArea())
            }
        }
        .background { if focused || barless { FocusWindowChrome() } }
        .overlay {
            if searching {
                SearchPalette(shown: $searching) { found, apart in
                    searching = false
                    // Option gives a note its own window, or brings forward the one it has.
                    if apart, let target = found.noteTarget { popOut(target) } else { openSource(found) }
                }
            }
        }
        .sheet(isPresented: $importing) { ObsidianImportSheet() }
        .foregroundStyle(Theme.fg)
        .onExitCommand(perform: focused ? { model.noteFocus = false } : nil)
        .onChange(of: section == .notes && note != nil, initial: true) { _, editing in
            model.noteFocus = editing ? false : nil
        }
        .onDisappear { model.noteFocus = nil }
        .onChange(of: model.openConvo, initial: true) { _, id in
            guard let id else { return }
            model.openConvo = nil
            section = .ask
            ask = .conversation(id)
        }
        .onChange(of: model.openSource, initial: true) { _, source in
            guard let source else { return }
            model.openSource = nil
            openSource(source)
        }
        .onChange(of: model.openMap, initial: true) { _, open in
            guard open else { return }
            model.openMap = false
            section = .map
        }
        .onChange(of: place) { old, _ in
            if travelling { travelling = false; return }
            // A run of quick moves in one section (arrowing down a list) is one step back, not twenty.
            let now = Date()
            if now.timeIntervalSince(lastMove) > 0.8 || behind.last?.section != old.section {
                behind.append(old)
                if behind.count > 100 { behind.removeFirst() }
            }
            lastMove = now
            ahead = []
        }
        .onChange(of: model.travel, initial: true) { _, step in
            guard step != 0 else { return }
            model.travel = 0
            travel(step)
        }
        .onChange(of: model.toggleSidebar, initial: true) { _, requested in
            guard requested else { return }
            model.toggleSidebar = false
            withAnimation { columns = sidebarShown ? .doubleColumn : .all }
        }
        .onChange(of: sidebarShown, initial: true) { _, shown in model.sidebarShown = shown }
        .onChange(of: reviewDay) { UserDefaults.standard.set(reviewDay?.timeIntervalSinceReferenceDate ?? 0, forKey: "review.day") }
        .onChange(of: reviewEnd) { UserDefaults.standard.set(reviewEnd?.timeIntervalSinceReferenceDate ?? 0, forKey: "review.end") }
        .onChange(of: model.openSearch, initial: true) { _, requested in
            guard requested else { return }
            model.openSearch = false
            searching.toggle()
        }
        .onChange(of: model.openImport, initial: true) { _, requested in
            guard requested else { return }
            model.openImport = false
            importing = true
        }
        .onChange(of: model.openToday, initial: true) { _, requested in
            guard requested else { return }
            model.openToday = false
            note = .today()
            section = .notes
            dailyJump = UUID()
        }
        .onChange(of: model.popOutNote, initial: true) { _, requested in
            guard requested else { return }
            model.popOutNote = false
            if section == .notes, let note { popOut(note) }
        }
        .onChange(of: model.composing, initial: true) { _, composing in
            guard composing else { return }
            model.composing = false
            note = NoteTarget(id: newID(), day: nil)
            section = .notes
        }
        .alert("Something went wrong", isPresented: .init(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK") { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: $section) {
                Label("Captures", systemImage: "tray").tag(Section.inbox)
                Label("Notes", systemImage: "book.closed").tag(Section.notes)
                Label("Map", systemImage: "map").tag(Section.map)
                Label("Review", systemImage: "checklist").tag(Section.review)
                Label("Ask", systemImage: "bubble.left.and.text.bubble.right").tag(Section.ask)
                Label("Browsing", systemImage: "globe").tag(Section.browsing)
            }
            .font(Theme.font(13))
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    model.openToday = true
                } label: {
                    Label("Today’s daily note", systemImage: "calendar")
                }.buttonStyle(.plain).help("Today’s daily note (⌥D)")
                Button { model.composing = true } label: {
                    Text("+ NEW NOTE").frame(maxWidth: .infinity)
                }
                .buttonStyle(ChunkyButtonStyle(height: 36, fontSize: 11))
                SyncButton(sync: model.sync, status: model.syncStatus)
                if model.library.total > 0 {
                    Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                    LibraryMeter(library: model.library) { section = .library }
                }
            }
            .padding(14)
        }
        .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
    }

    // MARK: Back and Forward

    /// What Back returns to: the section and what's open in it.
    private struct Place: Equatable {
        var section: Section
        var note: NoteTarget?
        var captureID: String?
        var ask: AskSelection
        var reviewDay: Date
    }

    private var place: Place {
        Place(section: section, note: note, captureID: captureID, ask: ask, reviewDay: reviewDayBinding.wrappedValue)
    }

    private func travel(_ step: Int) {
        let here = place
        // Skip entries that are where we already are (a note that was deleted, say, lands on the same view).
        var target: Place?
        while target == nil || target == here {
            guard let next = step < 0 ? behind.popLast() : ahead.popLast() else { return }
            target = next
        }
        guard let target else { return }
        if step < 0 { ahead.append(here) } else { behind.append(here) }
        travelling = true
        searching = false
        section = target.section
        note = target.note
        captureID = target.captureID
        ask = target.ask
        if target.reviewDay != here.reviewDay {
            reviewDay = target.reviewDay
            reviewCaptureID = nil
        }
        if place == here { travelling = false } // nothing moved, so nothing will clear it
    }

    // MARK: Review

    /// A day saved in defaults, so Review reopens on it.
    private static func kept(_ key: String) -> Date? {
        let stamp = UserDefaults.standard.double(forKey: key)
        return stamp == 0 ? nil : Date(timeIntervalSinceReferenceDate: stamp)
    }

    private var reviewRange: ReviewRange { ReviewRange(storedStart: reviewStart, end: reviewEnd) }

    /// The picked day while it's inside the range, else the first one.
    private var reviewDayBinding: Binding<Date> {
        Binding {
            let range = reviewRange
            return reviewDay.flatMap { $0 >= range.start && $0 <= range.end ? $0 : nil } ?? range.start
        } set: {
            guard $0 != reviewDay else { return }
            reviewDay = $0
            reviewCaptureID = nil
        }
    }

    private func setReviewStart(_ date: Date) {
        reviewStart = Calendar.current.startOfDay(for: date).timeIntervalSinceReferenceDate
        reviewDay = nil
        reviewCaptureID = nil
    }

    private func setReviewEnd(_ date: Date) {
        let day = Calendar.current.startOfDay(for: date)
        reviewEnd = day >= ReviewRange.yesterday ? nil : day
    }

    private func openSource(_ source: Capture) {
        if let target = source.noteTarget {
            note = target
            section = .notes
        } else {
            archived = source.archivedAt != nil
            open(source.id)
        }
    }

    /// Gives a note its own window and lets go of it here, so this window is free for the rest.
    private func popOut(_ target: NoteTarget) {
        openWindow(id: NoteWindow.id, value: target)
        if note?.id == target.id { note = nil }
    }

    private func open(_ id: String) {
        query = ""
        section = .inbox
        captureID = id
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(Theme.font(13)).foregroundStyle(Theme.muted)
    }
}

/// Takes the toolbar off the window, for focus mode and the sections that have nothing to put in it.
/// SwiftUI's windowToolbar visibility can leave the split view toolbar in place.
/// Scope the change to this window and restore its settings afterwards.
private struct FocusWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    func updateNSView(_ view: ChromeView, context: Context) {}

    final class ChromeView: NSView {
        private var restore: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            restore?()
            restore = nil
            guard let window else { return }
            let visible = window.toolbar?.isVisible
            let title = window.titleVisibility
            let transparent = window.titlebarAppearsTransparent
            restore = { [weak window] in
                window?.titleVisibility = title
                window?.titlebarAppearsTransparent = transparent
                if let visible { window?.toolbar?.isVisible = visible }
            }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.toolbar?.isVisible = false
        }
    }
}

// MARK: - Captures

/// Captures by day, newest first, or search results while there's a query.
struct CaptureList: View {
    let archived: Bool
    let query: String
    @Binding var selection: String?
    @Environment(MacModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var summaries: [CaptureSummary] = []
    @State private var pendingDelete: CaptureSummary?

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16, pinnedViews: []) {
                    if summaries.isEmpty {
                        Text(searching ? "No matches." : archived ? "Nothing archived." : "Nothing captured yet.")
                            .font(Theme.font(13)).foregroundStyle(Theme.muted)
                    }
                    if searching {
                        ForEach(summaries) { s in row(s) { SearchRow(summary: s, query: query) } }
                    } else {
                        ForEach(days, id: \.day) { group in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Text(group.day.dayLabel).label()
                                    Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                                }
                                ForEach(group.items) { s in
                                    row(s) {
                                        HistoryRow(summary: s, isToday: Calendar.current.isDateInToday(group.day))
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: selection) { if let selection { proxy.scrollTo(selection) } }
        }
        .background(Theme.bg)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        .onDeleteCommand { if let s = summaries.first(where: { $0.id == selection }) { pendingDelete = s } }
        .confirmationDialog("Delete this capture everywhere?", isPresented: .init(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { s in
            Button("Delete Everywhere", role: .destructive) { model.delete(s.id); selection = nil }
        } message: { _ in
            Text("It goes from this Mac, the hub and your other devices.")
        }
        .task(id: "\(archived)|\(query)") { await observe() }
    }

    private func row(_ s: CaptureSummary, @ViewBuilder content: () -> some View) -> some View {
        content()
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Theme.fg, lineWidth: selection == s.id ? 1.5 : 0)
                .padding(.top, searching ? 18 : 22)) // around the card, not the time above it
            .contentShape(Rectangle())
            .onTapGesture { selection = s.id }
            .contextMenu {
                Button(s.capture.archivedAt == nil ? "Archive" : "Unarchive") {
                    model.setArchived(s.id, s.capture.archivedAt == nil, undo: undoManager)
                }
                Button("Delete Everywhere…", role: .destructive) { pendingDelete = s }
            }
            .id(s.id)
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !summaries.isEmpty else { return .ignored }
        let i = summaries.firstIndex { $0.id == selection } ?? (step > 0 ? -1 : summaries.count)
        selection = summaries[max(0, min(summaries.count - 1, i + step))].id
        return .handled
    }

    private var days: [(day: Date, items: [CaptureSummary])] {
        var out: [(day: Date, items: [CaptureSummary])] = []
        for s in summaries {
            let d = Calendar.current.startOfDay(for: s.capture.createdAt)
            if out.last?.day == d { out[out.count - 1].items.append(s) } else { out.append((d, [s])) }
        }
        return out
    }

    private func observe() async {
        let q = query, archived = archived
        let observation = ValueObservation.tracking { db in
            q.trimmingCharacters(in: .whitespaces).isEmpty
                ? try AppDatabase.recentSummaries(db, archived: archived, limit: 2000)
                : try AppDatabase.search(db, q)
        }
        do {
            for try await value in observation.values(in: model.db.writer) { summaries = value }
        } catch {
            model.lastError = error.localizedDescription
        }
    }
}

// MARK: - Photo captions

/// How many photos have a caption, and the switch for the local model's run.
struct LibraryMeter: View {
    let library: LibraryDescriber
    /// Clicking the count shows the photos.
    var open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { open?() } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("PHOTO CAPTIONS").label()
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Theme.fg.opacity(0.15))
                            Rectangle().fill(Theme.fg).frame(width: geo.size.width * fraction)
                        }
                    }
                    .frame(height: 6)
                    Text("\(library.described.formatted()) / \(library.total.formatted()) DESCRIBED").label()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(open == nil)
            .help("Show every photo and its caption")
            if let status {
                Text(status).label().fixedSize(horizontal: false, vertical: true)
            }
            if let error = library.error {
                Text(error).font(Theme.font(10)).foregroundStyle(Theme.pink)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if library.running || library.remaining > 0 {
                Button { library.running ? library.stop() : library.start() } label: {
                    Text(library.running ? "STOP" : "DESCRIBE").font(Theme.font(11, .bold)).tracking(1.1)
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(OutlineButtonStyle(radius: 10))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var fraction: Double {
        library.total == 0 ? 0 : Double(library.described) / Double(library.total)
    }

    private var status: String? {
        switch library.phase {
        case .idle: nil
        case .starting: "LOADING THE MODEL…"
        case .waitingForFiles: "WAITING FOR PHOTOS TO DOWNLOAD"
        case .describing:
            if let s = library.lastSeconds { "DESCRIBING · \(Int(s.rounded())) S A PHOTO" } else { "DESCRIBING…" }
        }
    }
}
