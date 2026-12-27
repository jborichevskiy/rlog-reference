import SwiftUI

/// Browsing history, newest first, read straight from the hub: two tight lines a page,
/// with a run of visits to the same page folded into one. The field at the bottom searches
/// titles and links on the hub. Tap opens the page; hold for the link.
struct BrowsingView: View {
    /// What to search for on arrival (from Search's WEB row).
    var query = ""
    @Environment(\.openURL) private var openURL
    @State private var text = ""
    @State private var rows: [VisitRow] = []
    @State private var loading = false
    @State private var error: String?
    /// False once the hub has no older visits for this search.
    @State private var more = true
    @State private var started = false
    @FocusState private var focused: Bool

    static let page = 500
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            BackLink()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(days, id: \.day) { group in
                        HStack(spacing: 8) {
                            Text(group.day.dayLabel).label()
                            Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                        }
                        .padding(.top, 14).padding(.bottom, 4)
                        ForEach(group.items) { row($0) }
                    }
                    if more, !rows.isEmpty {
                        // Reaching the end asks for the next page.
                        Text("LOADING…").label().padding(.vertical, 12)
                            .task { await load(reset: false) }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .overlay {
                if rows.isEmpty {
                    Text(error ?? (loading || !started ? "Loading…" : "No pages found."))
                        .font(Theme.font(13)).foregroundStyle(error == nil ? Theme.muted : Theme.pink)
                        .multilineTextAlignment(.center)
                }
            }
            field
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            guard !started else { return }
            text = query
        }
        .task(id: trimmed) {
            // Wait out the typing before asking the hub.
            if started { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            await load(reset: true)
            started = true
        }
    }

    private func row(_ r: VisitRow) -> some View {
        Button {
            if let url = r.url { openURL(url) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.title).font(Theme.font(13)).lineLimit(1)
                Text([r.date.clock, r.host, r.duration, r.count > 1 ? "×\(r.count)" : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(Theme.font(10)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Link") { UIPasteboard.general.string = r.visit.url }
            if let url = r.url { ShareLink("Share", item: url) }
        }
    }

    private var days: [(day: Date, items: [VisitRow])] {
        var out: [(day: Date, items: [VisitRow])] = []
        for r in VisitRow.collapsed(rows) {
            let d = Calendar.current.startOfDay(for: r.date)
            if out.last?.day == d { out[out.count - 1].items.append(r) } else { out.append((d, [r])) }
        }
        return out
    }

    private func load(reset: Bool) async {
        guard reset || !loading else { return }
        let asked = trimmed
        loading = true
        defer { loading = false }
        do {
            let page = try await VisitRow.load(query: asked, before: reset ? nil : rows.last?.date, limit: Self.page)
            guard asked == trimmed else { return }
            rows = reset ? page : VisitRow.appending(page, to: rows)
            more = page.count == Self.page
            error = nil
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            if reset { rows = [] }
            more = false
            self.error = error.localizedDescription
        }
    }

    private var field: some View {
        HStack(spacing: 10) {
            PixelIcon.search
            TextField("Search pages", text: $text, prompt: Text("Search pages you visited…").foregroundStyle(Theme.muted))
                .font(Theme.font(15))
                .focused($focused)
                .submitLabel(.done)
                .onSubmit { focused = false }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.webSearch)
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Text("×").font(Theme.font(20)).foregroundStyle(Theme.muted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 56)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.fg, lineWidth: 1.5))
    }
}
