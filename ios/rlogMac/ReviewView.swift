import GRDB
import SwiftUI

/// The days a review covers. It ends yesterday unless told otherwise, so today's captures
/// stay out until the day is over.
nonisolated struct ReviewRange: Equatable, Sendable {
    var start: Date
    var end: Date

    static let startKey = "review.start"
    /// A note with this title is copied into a new weekly note.
    static let templateTitle = "Weekly review template"

    static var yesterday: Date {
        let cal = Calendar.current
        return cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: Date()))!
    }

    /// `storedStart` is the saved first day (0 for none: the week ending on the last day).
    /// `end` is the last day, nil for yesterday.
    init(storedStart: Double, end: Date?) {
        let cal = Calendar.current
        let last = min(end.map { cal.startOfDay(for: $0) } ?? Self.yesterday, Self.yesterday)
        let week = cal.date(byAdding: .day, value: -6, to: last)!
        let first = storedStart == 0 ? week : cal.startOfDay(for: Date(timeIntervalSinceReferenceDate: storedStart))
        self.start = min(first, last)
        self.end = last
    }

    var days: [Date] {
        let cal = Calendar.current
        var out: [Date] = []
        var d = start
        while d <= end {
            out.append(d)
            d = cal.date(byAdding: .day, value: 1, to: d)!
        }
        return out
    }

    /// "2026-W51" (Obsidian's weekly-note name): the ISO week the range ends in, which names the weekly note.
    var weekName: String {
        let parts = Calendar(identifier: .iso8601).dateComponents([.yearForWeekOfYear, .weekOfYear], from: end)
        return String(format: "%04d-W%02d", parts.yearForWeekOfYear!, parts.weekOfYear!)
    }
}

/// Everything from one day: its captures (archived ones too, for the list to leave out) and the notes that belong to it.
nonisolated struct ReviewDay: Equatable, Sendable {
    /// Start of the day this was fetched for; nil for the empty placeholder.
    var day: Date?
    /// Oldest first.
    var captures: [CaptureSummary] = []
    /// The day's daily note, and notes created or last edited that day.
    var notes: [Capture] = []

    /// `omitting` is a note title to leave out: the weekly note, which is open beside the list.
    /// Left out here rather than when drawing, so typing in it doesn't change this value
    /// (and redraw the whole list) on every keystroke.
    static func fetch(_ db: Database, for day: Date, omitting: String? = nil) throws -> ReviewDay {
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)!
        let captures = try Capture
            .filter(sql: "kind IS NOT 'note'")
            .filter(Capture.Columns.createdAt >= start && Capture.Columns.createdAt < end)
            .filter(Capture.Columns.deletion == nil || Capture.Columns.deletion != Capture.Deletion.everywhere.rawValue)
            .including(all: Capture.attachments.order(Attachment.Columns.createdAt))
            .order(Capture.Columns.createdAt)
            .asRequest(of: CaptureSummary.self)
            .fetchAll(db)
        let notes = try Capture
            .filter(Column("kind") == "note" && Capture.Columns.deletion == nil)
            .filter(Column("daily_date") == NoteTarget.localDay(start)
                || (Capture.Columns.createdAt >= start && Capture.Columns.createdAt < end)
                || (Capture.Columns.updatedAt >= start && Capture.Columns.updatedAt < end))
            .filter(sql: "? IS NULL OR title IS NULL OR title != ? COLLATE NOCASE", arguments: [omitting, omitting])
            .order(Capture.Columns.createdAt)
            .fetchAll(db)
        return ReviewDay(day: start, captures: captures, notes: notes)
    }
}

/// Reading back a stretch of days, one at a time: the day's map beside its captures and
/// notes. A capture opens in place for playing, fixing its transcript and archiving.
/// The weekly note sits in the detail column (`ReviewNotePane`).
struct ReviewView: View {
    let range: ReviewRange
    let setStart: (Date) -> Void
    let setEnd: (Date) -> Void
    @Binding var day: Date
    @Binding var selection: String?
    @Binding var noteShown: Bool
    let openNote: (NoteTarget) -> Void
    /// Room to leave at the bar's left for the window's buttons, when they sit over it.
    var leading: CGFloat = 0
    @State private var pickingStart = false
    @State private var pickingEnd = false
    /// The capture under the pointer in the list, lit up on the map.
    @State private var hovered: String?

    /// How wide the map and the list start out: a narrow map, a list about as wide as a phone,
    /// and the rest of the window for the weekly note. All three can be dragged.
    static let mapWidth: CGFloat = 250
    static let listWidth: CGFloat = 430

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
            HSplitView {
                MacMapView(day: $day, selection: $selection, controls: false, highlight: hovered, remember: "review.map")
                    .frame(minWidth: 180, idealWidth: ReviewView.mapWidth, maxWidth: .infinity, maxHeight: .infinity)
                ReviewDayList(day: day, weekName: range.weekName, selection: $selection, hovered: $hovered, openNote: openNote)
                    .frame(minWidth: 300, idealWidth: ReviewView.listWidth, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.bg)
        .onExitCommand { selection = nil }
    }

    private var bar: some View {
        HStack(spacing: 14) {
            dateButton(range.start, picking: $pickingStart, in: Date.distantPast...range.end, set: setStart,
                       help: "First day of the review")
            Text("→").font(Theme.font(12))
            dateButton(range.end, picking: $pickingEnd, in: range.start...ReviewRange.yesterday, set: setEnd,
                       help: "Last day of the review")
            step("‹", "Previous day (⇧⌘[)", by: -1).keyboardShortcut("[", modifiers: [.command, .shift])
            // The day before, the day and the day after; the arrows and the range reach the rest.
            HStack(spacing: 0) {
                ForEach(near, id: \.self) { d in
                    Button { day = d } label: {
                        Text(d.formatted(.dateTime.weekday(.abbreviated).day()).uppercased())
                            .font(Theme.font(10, .medium)).tracking(1.2).fixedSize()
                            .foregroundStyle(d == day ? Theme.onSolid : Theme.fg)
                            .padding(.horizontal, 16).frame(height: 28)
                            .background(d == day ? Theme.solid : .clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(d == day ? .isSelected : [])
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.fg, lineWidth: 1.5))
            step("›", "Next day (⇧⌘])", by: 1).keyboardShortcut("]", modifiers: [.command, .shift])
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 12).padding(.leading, leading)
    }

    /// The picked day and the days of the range on either side of it.
    private var near: [Date] {
        let days = range.days
        guard let at = days.firstIndex(of: day) else { return [day] }
        return Array(days[max(at - 1, 0)...min(at + 1, days.count - 1)])
    }

    private func dateButton(_ date: Date, picking: Binding<Bool>, in allowed: ClosedRange<Date>,
                            set: @escaping (Date) -> Void, help: String) -> some View {
        Button { picking.wrappedValue = true } label: {
            Text(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()).uppercased())
                .font(Theme.font(10, .medium)).tracking(1.2).fixedSize()
                .padding(.horizontal, 14).frame(height: 28)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.fg, lineWidth: 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .popover(isPresented: picking, arrowEdge: .bottom) {
            DatePicker("", selection: Binding(get: { date }, set: { set($0); picking.wrappedValue = false }),
                       in: allowed, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .padding(12)
        }
    }

    private func step(_ glyph: String, _ help: String, by offset: Int) -> some View {
        let days = range.days
        let target = days.firstIndex(of: day).map { $0 + offset }.flatMap { days.indices.contains($0) ? days[$0] : nil }
        return Button { if let target { day = target } } label: {
            Text(glyph).font(Theme.font(15)).frame(width: 22, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .opacity(target == nil ? 0.3 : 1)
        .help(help)
    }
}

/// One day's captures, then its notes. The picked capture opens in place.
private struct ReviewDayList: View {
    let day: Date
    let weekName: String
    @Binding var selection: String?
    @Binding var hovered: String?
    let openNote: (NoteTarget) -> Void
    @Environment(MacModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var data = ReviewDay()
    /// Archived captures are done with, so a review leaves them out unless asked.
    @AppStorage("review.showArchived") private var showArchived = false
    /// How far down the list is, kept (with its day) so a restart comes back to the same place.
    @State private var position = ScrollPosition()
    /// The day whose place has been put back, after which scrolling is recorded again.
    @State private var settled: Date?
    private static let placeKey = "review.listPlace"

    var body: some View {
        // Until the new day's fetch lands, show nothing rather than the previous day.
        let loaded = data.day == day
        let shown = loaded ? data : ReviewDay()
        let archivedCount = shown.captures.count { $0.capture.archivedAt != nil }
        let captures = showArchived ? shown.captures : shown.captures.filter { $0.capture.archivedAt == nil }
        let notes = shown.notes
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: a day is short, and closing a tall capture above the one being opened
                // needs real heights for the scroll to land on it.
                VStack(alignment: .leading, spacing: 12) {
                    heading("CAPTURES") {
                        if archivedCount > 0 {
                            Button(showArchived ? "HIDE ARCHIVED" : "SHOW \(archivedCount) ARCHIVED") { showArchived.toggle() }
                                .buttonStyle(.plain).pointerStyle(.link)
                                .font(Theme.font(10, .medium)).tracking(1.2).foregroundStyle(Theme.muted)
                        }
                    }
                    if loaded, captures.isEmpty {
                        empty(shown.captures.isEmpty ? "Nothing captured." : "Everything here is archived.")
                    }
                    ForEach(captures) { s in capture(s) }
                    heading("NOTES").padding(.top, 10)
                    if loaded, notes.isEmpty { empty("No notes written or edited.") }
                    ForEach(notes) { note in noteRow(note) }
                }
                .padding(16)
            }
            // No scroll bar. With a mouse attached the bar takes a strip of its own, and showing it
            // narrows the rows: an open capture's photo grid then gets shorter, the list fits again,
            // the bar goes, the grid grows back, and the window lays itself out forever.
            .scrollIndicators(.never)
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                guard settled == day else { return }
                UserDefaults.standard.set([day.timeIntervalSinceReferenceDate, Double(y)], forKey: Self.placeKey)
            }
            .onChange(of: loaded, initial: true) {
                guard loaded, settled != day else { return }
                let kept = UserDefaults.standard.array(forKey: Self.placeKey) as? [Double]
                let day = day
                // Once the rows are laid out.
                DispatchQueue.main.async {
                    if let kept, kept.count == 2, kept[0] == day.timeIntervalSinceReferenceDate, kept[1] > 0 {
                        position.scrollTo(y: kept[1])
                    }
                    settled = day
                }
            }
            .onChange(of: selection) {
                guard let selection else { return }
                // After the layout settles: the capture that just closed may have been screens tall,
                // leaving the view past the end. This brings the new one back, and moves nothing if it's in view.
                DispatchQueue.main.async {
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) { proxy.scrollTo(selection) }
                }
            }
        }
        .background(Theme.bg)
        // The open capture was archived (or deleted) and has left the list.
        .onChange(of: captures.map(\.id)) { _, ids in
            if loaded, let selection, !ids.contains(selection) { self.selection = nil }
        }
        .task(id: "\(day.timeIntervalSinceReferenceDate)|\(weekName)") {
            let day = day, weekName = weekName
            // Every save anywhere reruns this; only a real change to the day is passed on.
            let observation = ValueObservation.tracking { db in try ReviewDay.fetch(db, for: day, omitting: weekName) }
                .removeDuplicates()
            do {
                for try await value in observation.values(in: model.db.writer) { data = value }
            } catch {
                model.lastError = error.localizedDescription
            }
        }
    }

    private func heading(_ text: String, @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        HStack(spacing: 8) {
            Text(text).label()
            Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
            trailing()
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(Theme.font(13)).foregroundStyle(Theme.muted)
    }

    @ViewBuilder private func capture(_ s: CaptureSummary) -> some View {
        let archived = s.capture.archivedAt != nil
        Group {
            if selection == s.id {
                MacCaptureDetail(captureID: s.id, embedded: true, close: { selection = nil })
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: 1.5))
            } else {
                HistoryRow(summary: s, isToday: false, lineLimit: 4)
                    .overlay(alignment: .topTrailing) {
                        if archived { Text("ARCHIVED").label() }
                    }
                    .opacity(archived ? 0.55 : 1)
                    .onTapGesture { selection = s.id }
            }
        }
        .onHover { inside in
            if inside { hovered = s.id } else if hovered == s.id { hovered = nil }
        }
        .contextMenu {
            Button(archived ? "Unarchive" : "Archive") { model.setArchived(s.id, !archived, undo: undoManager) }
        }
        .id(s.id)
    }

    private func noteRow(_ note: Capture) -> some View {
        Button { openNote(NoteTarget(id: note.id, day: note.dailyDate)) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(note.noteName).font(Theme.font(14, .bold)).lineLimit(1)
                    Text(label(note)).label().lineLimit(1)
                    Spacer()
                    Text("OPEN ↗").font(Theme.font(10, .medium)).tracking(1.2)
                }
                if let text = note.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    Text(text).font(Theme.font(13)).lineSpacing(3).foregroundStyle(Theme.muted).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open in its own window")
    }

    /// "DAILY · CREATED 8:05 AM · EDITED 9:40 PM": why the note is under this day.
    private func label(_ note: Capture) -> String {
        let cal = Calendar.current
        var parts: [String] = []
        if note.dailyDate != nil { parts.append("DAILY") }
        let createdHere = cal.isDate(note.createdAt, inSameDayAs: day)
        if createdHere { parts.append("CREATED " + note.createdAt.clock) }
        if !createdHere || note.updatedAt.timeIntervalSince(note.createdAt) > 60 {
            parts.append("EDITED " + (cal.isDate(note.updatedAt, inSameDayAs: day)
                ? note.updatedAt.clock
                : note.updatedAt.formatted(.dateTime.month(.abbreviated).day()).uppercased()))
        }
        return parts.joined(separator: " · ")
    }
}

/// The weekly note beside the review: the note titled like the range's week ("2026-W51").
/// Nothing is created until asked for; a new one starts from the template note, if there is one.
struct ReviewNotePane: View {
    let name: String
    @Binding var shown: Bool
    let openNote: (NoteTarget) -> Void
    let openCapture: (String) -> Void
    @Environment(MacModel.self) private var model
    @State private var found = Lookup()
    @State private var looked: String?

    private nonisolated struct Lookup: Equatable, Sendable {
        var id: String?
        var template: String?
    }

    var body: some View {
        Group {
            if !shown {
                prompt("The weekly note is hidden.", button: "SHOW \(name)") { shown = true }
            } else if looked != name {
                Color.clear
            } else if let id = found.id {
                let target = NoteTarget(id: id, day: nil)
                NotebookEditor(db: model.db, target: target, sync: model.sync, syncStatus: model.syncStatus,
                               openNote: openNote, openCapture: openCapture,
                               popOut: { openNote(target); shown = false })
                    .id(target)
                    .environment(\.noteResizesFromAnywhere, true)
                    .environment(\.noteScrollKey, "review.noteScroll." + id)
            } else {
                prompt(found.template == nil
                        ? "No note called \(name) yet."
                        : "No note called \(name) yet. It will start from “\(ReviewRange.templateTitle)”.",
                       button: "CREATE \(name)", action: create)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: name) {
            let name = name
            let observation = ValueObservation.tracking { db in
                Lookup(id: try Self.note(db, titled: name)?.id,
                       template: try Self.note(db, titled: ReviewRange.templateTitle)?.text)
            }
            .removeDuplicates()
            do {
                for try await value in observation.values(in: model.db.writer) {
                    found = value
                    looked = name
                }
            } catch {
                model.lastError = error.localizedDescription
            }
        }
    }

    private nonisolated static func note(_ db: Database, titled title: String) throws -> Capture? {
        try Capture
            .filter(sql: "kind = 'note' AND deletion IS NULL AND title = ? COLLATE NOCASE", arguments: [title])
            .order(Capture.Columns.createdAt)
            .fetchOne(db)
    }

    private func create() {
        do {
            _ = try model.db.saveNote(NoteTarget(id: newID(), day: nil), previous: nil, title: name,
                                      text: found.template ?? "")
            model.kick()
        } catch {
            model.lastError = error.localizedDescription
        }
    }

    private func prompt(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 14) {
            Text(text).font(Theme.font(13)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            Button(action: action) {
                Text(button).font(Theme.font(11, .bold)).tracking(1.1).padding(.horizontal, 16).frame(height: 32)
            }
            .buttonStyle(OutlineButtonStyle(radius: 10))
        }
        .padding(28)
    }
}
