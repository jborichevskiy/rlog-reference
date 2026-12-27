import GRDB
import SwiftUI

/// Local captures grouped by day, newest first, with per-capture sync state.
/// Tap a card to open it; long-press to archive or delete. Archived captures are hidden
/// unless the archive toggle (next to LIST | MAP) is on. LIST | MAP switches to the day map.
struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("historyMode") private var mode: HistoryMode = .list
    @State private var summaries: [CaptureSummary] = []
    @State private var pendingDelete: CaptureSummary?
    @State private var showArchived = false

    var body: some View {
        if mode == .map { HistoryMapView(mode: $mode) } else { list }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    BackLink()
                    PageTitle(text: showArchived ? "Archived" : "History")
                }
                if summaries.isEmpty {
                    Text(showArchived ? "Nothing archived." : "Nothing captured yet.")
                        .font(Theme.font(14)).foregroundStyle(Theme.muted)
                }
                ForEach(days, id: \.day) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(group.day.dayLabel).label()
                            Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                        }
                        ForEach(group.items) { s in
                            NavigationLink(value: HomeView.Route.capture(s.id)) {
                                HistoryRow(summary: s, isToday: Calendar.current.isDateInToday(group.day))
                            }
                            .buttonStyle(.plain)
                            // The one still being captured is open full-screen already.
                            .disabled(s.capture.status != .done)
                            .contextMenu { captureMenu(for: s) }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 80) // clear of the archive toggle and LIST | MAP switch
        }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 12) {
                archiveToggle
                HistoryModeSwitch(mode: $mode)
            }
            .padding(.trailing, 20).padding(.bottom, 12)
        }
        .refreshable { await model.sync.kick(force: true) }
        .confirmationDialog(
            "Delete this log?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { pending in
            Button("Delete", role: .destructive) { model.delete(pending.id) }
        } message: { _ in
            Text("Removes it from this phone and the server. This can't be undone.")
        }
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task(id: showArchived) {
            let archived = showArchived
            let observation = ValueObservation.tracking { db in try AppDatabase.recentSummaries(db, archived: archived) }
            do {
                for try await value in observation.values(in: model.db.writer) { summaries = value }
            } catch {
                model.show(error)
            }
        }
    }

    // MARK: Archive / delete

    private var archiveToggle: some View {
        Button { showArchived.toggle() } label: {
            Image(systemName: "archivebox")
                .font(.system(size: 17))
                .foregroundStyle(showArchived ? Theme.onSolid : Theme.fg)
                .frame(width: 44, height: 44)
                .background(showArchived ? Theme.solid : Theme.bg, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show archived")
        .accessibilityAddTraits(showArchived ? .isSelected : [])
    }

    /// Long-press menu. A capture still being recorded can't be archived or deleted.
    @ViewBuilder private func captureMenu(for s: CaptureSummary) -> some View {
        if s.capture.status == .done {
            if s.capture.archivedAt == nil {
                Button("Archive", systemImage: "archivebox") { model.setArchived(s.id, true) }
            } else {
                Button("Unarchive", systemImage: "tray.and.arrow.up") { model.setArchived(s.id, false) }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = s }
        }
    }

    private var days: [(day: Date, items: [CaptureSummary])] {
        let cal = Calendar.current
        var out: [(day: Date, items: [CaptureSummary])] = []
        for s in summaries {
            let d = cal.startOfDay(for: s.capture.createdAt)
            if out.last?.day == d { out[out.count - 1].items.append(s) } else { out.append((d, [s])) }
        }
        return out
    }
}
