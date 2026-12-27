import SwiftUI

/// One hub per app. Keep request metadata in memory for this launch only.
@Observable final class SyncActivity {
    static let shared = SyncActivity()
    struct Entry: Identifiable {
        let id = UUID()
        let name: String
        let start = Date()
        var end: Date?
        var result = ""
        var failed = false
    }
    private(set) var active: [Entry] = []
    private(set) var recent: [Entry] = []

    func begin(_ name: String) -> UUID {
        let entry = Entry(name: name)
        active.append(entry)
        return entry.id
    }

    func finish(_ id: UUID, _ result: String, failed: Bool = false) {
        guard let index = active.firstIndex(where: { $0.id == id }) else { return }
        var entry = active.remove(at: index)
        entry.end = Date()
        entry.result = result
        entry.failed = failed
        recent.insert(entry, at: 0)
        if recent.count > 100 { recent.removeLast() }
    }

    func record(_ message: String, failed: Bool = false) {
        finish(begin(message), "", failed: failed)
    }

}

struct SyncButton: View {
    let sync: SyncEngine
    let status: SyncEngine.Status
    var mark: SyncIndicator.State?
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Group {
                if let mark { SyncIndicator(mark: mark) }
                else { SyncIndicator(status: status) }
            }
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .frame(minWidth: 24, minHeight: 24)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show sync activity")
        .accessibilityHint("Shows sync activity")
        .sheet(isPresented: $showing) {
            SyncActivityView(sync: sync, status: status)
        }
    }
}

private struct SyncActivityView: View {
    let sync: SyncEngine
    let status: SyncEngine.Status
    @Environment(\.dismiss) private var dismiss
    private let log = SyncActivity.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sync activity").font(.headline)
                Spacer()
                Button("Sync now") { Task { await sync.kick(force: true) } }
                    .disabled(status.running)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            List {
                Section {
                    Text(status.phase.description)
                    Text("\(status.pending) outgoing changes at last check")
                    if let last = status.lastSuccess {
                        Text("Last success \(last.formatted(date: .abbreviated, time: .standard))")
                    }
                    if let retry = status.retryAfter {
                        TimelineView(.explicit([Date.now, retry])) { tick in
                            if retry > tick.date {
                                Text("Automatic sync paused until \(retry.formatted(date: .omitted, time: .standard))")
                            } else {
                                Text("Waiting for the next sync attempt")
                            }
                        }
                    }
                }
                if let media = status.media, media.total > 0 {
                    Section("Media on this device") {
                        ProgressView(value: Double(media.local), total: Double(media.total)) {
                            Text("\(media.local) of \(media.total) files saved locally")
                                .monospacedDigit()
                        }.tint(Theme.teal)
                        if media.remaining > 0 {
                            Text("\(media.remaining) left · \(media.photosLeft) photos · \(media.audioLeft) audio files")
                            Text("Missing files download newest first. Files already here are skipped.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !log.active.isEmpty {
                    Section("In progress") {
                        TimelineView(.periodic(from: .now, by: 1)) { tick in
                            ForEach(log.active) { row($0, now: tick.date) }
                        }
                    }
                }
                Section("Recent · this session") {
                    if log.recent.isEmpty { Text("No attempts yet") }
                    ForEach(log.recent) { row($0, now: .now) }
                }
            }
        }
        .font(.body).foregroundStyle(.primary).buttonStyle(.automatic).labelStyle(.titleAndIcon)
        #if os(macOS)
        .frame(width: 510, height: 540)
        #endif
    }

    private func row(_ entry: SyncActivity.Entry, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.name)
            HStack {
                Text(entry.start.formatted(date: .omitted, time: .standard))
                if entry.end == nil || !entry.result.isEmpty {
                    Text("\((entry.end ?? now).timeIntervalSince(entry.start), specifier: "%.2f") s")
                }
                Text(entry.result)
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.foregroundStyle(entry.failed ? Color.red : Color.primary)
    }
}
