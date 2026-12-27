import SwiftUI

/// Browsing history as a dense table, newest first, read straight from the hub: it isn't
/// synced to this Mac, so it needs the hub in reach. Search runs on the hub over titles, URLs and the text of pages,
/// and a row whose page matched shows where under its title.
struct BrowsingView: View {
    @Binding var selection: APIClient.Visit?
    @State private var rows: [VisitRow] = []
    @State private var selected: VisitRow.ID?
    /// `-rlogQuery "…"` opens with a search typed and its first row selected (for screenshots).
    @State private var query = UserDefaults.standard.string(forKey: "rlogQuery") ?? ""
    @State private var debugSelect = UserDefaults.standard.string(forKey: "rlogQuery") != nil
    /// Fold a run of visits to the same page into its first row, with a count.
    @AppStorage("browsingCollapse") private var collapse = true
    @State private var loading = false
    @State private var error: String?
    /// False once the hub has no older visits for this query.
    @State private var more = true

    var body: some View {
        let shown = collapse ? VisitRow.collapsed(rows) : rows
        Table(shown, selection: $selected) {
            TableColumn("TIME") { cell($0.when, Theme.muted) }.width(min: 100, ideal: 112, max: 130)
            TableColumn("TITLE") { r in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        cell(r.title, Theme.fg)
                        if r.count > 1 { cell("×\(r.count)", Theme.muted).layoutPriority(1) }
                    }
                    if let excerpt = r.visit.excerpt {
                        Text(VisitRow.excerpt(excerpt) { $0.foregroundColor = Theme.pink })
                            .font(Theme.font(10)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.tail)
                    }
                }
            }.width(min: 160, ideal: 360)
            TableColumn("SITE") { cell($0.host, Theme.muted) }.width(min: 80, ideal: 150, max: 260)
            TableColumn("FOR") { cell($0.duration, Theme.muted) }.width(min: 36, ideal: 44, max: 70)
            TableColumn("ON") { cell($0.visit.device, Theme.muted) }.width(min: 50, ideal: 70, max: 140)
        }
        .contextMenu(forSelectionType: VisitRow.ID.self) { ids in
            if let r = rows.first(where: { ids.contains($0.id) }) {
                Button("Open") { open(r) }
                Button("Copy Link") { copy(r.visit.url) }
            }
        } primaryAction: { ids in
            if let r = rows.first(where: { ids.contains($0.id) }) { open(r) }
        }
        .environment(\.defaultMinListRowHeight, 20)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .safeAreaInset(edge: .bottom, spacing: 0) { footer(shown.count) }
        .searchable(text: $query, placement: .toolbar, prompt: "Search titles, links and page text")
        .toolbar {
            Toggle("Fold Repeats", isOn: $collapse).toggleStyle(.button)
                .help("Show a run of visits to the same page as one row")
        }
        .onChange(of: selected) { selection = rows.first { $0.id == selected }?.visit }
        .task(id: query) {
            // Wait out the typing before asking the hub.
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            await load(reset: true)
        }
    }

    private func cell(_ text: String, _ color: Color) -> some View {
        Text(text).font(Theme.font(11)).foregroundStyle(color).lineLimit(1).truncationMode(.tail)
    }

    private func footer(_ shown: Int) -> some View {
        HStack(spacing: 12) {
            if let error {
                Text(error).font(Theme.font(10)).foregroundStyle(Theme.pink).lineLimit(1)
            } else if let last = rows.last {
                Text("\(shown.formatted()) ROWS · BACK TO \(last.date.formatted(.dateTime.month(.abbreviated).day().year()).uppercased())").label()
            } else {
                Text(loading ? "LOADING…" : "NOTHING FOUND").label()
            }
            Spacer()
            if loading {
                ProgressView().controlSize(.small)
            } else if more, !rows.isEmpty {
                Button("OLDER") { Task { await load(reset: false) } }
                    .buttonStyle(.plain).font(Theme.font(10, .bold)).tracking(1.3)
            }
        }
        .padding(.horizontal, 12).frame(height: 26)
        .background(Theme.surface)
    }

    private func load(reset: Bool) async {
        let asked = query
        loading = true
        defer { loading = false }
        do {
            let page = try await VisitRow.load(query: asked, before: reset ? nil : rows.last?.date)
            guard asked == query else { return }
            if reset {
                rows = page
                selected = debugSelect ? page.first?.id : nil
                debugSelect = false
            } else {
                rows = VisitRow.appending(page, to: rows)
            }
            more = page.count == APIClient.visitsPage
            error = nil
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func open(_ r: VisitRow) {
        if let url = r.url { NSWorkspace.shared.open(url) }
    }
}

private extension VisitRow {
    /// "DEC 16  3:41 PM"
    var when: String { date.formatted(.dateTime.month(.abbreviated).day()).uppercased() + "  " + date.clock }
}

private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private func action(_ title: String) -> some View {
    Text(title).font(Theme.font(11, .bold)).tracking(1.1).padding(.horizontal, 14).frame(minHeight: 30)
}

/// One visit in full: the whole title and link, which the table cuts short, and the text of
/// the page when the hub has it. The text is asked for here, for the one page being looked at.
struct VisitDetail: View {
    let visit: APIClient.Visit
    @State private var page: Loaded = .loading

    private enum Loaded {
        case loading, none, failed(String)
        case text(APIClient.PageText)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let date = parseISO(visit.ts) {
                    Text("\(date.dayLabel) · \(date.clock) · \(visit.browser.uppercased()) ON \(visit.device.uppercased())").label()
                }
                Text(visit.title ?? visit.url).font(Theme.font(18, .light)).textSelection(.enabled)
                Text(visit.url).font(Theme.font(11)).foregroundStyle(Theme.muted).textSelection(.enabled)
                HStack(spacing: 10) {
                    Button { if let url = URL(string: visit.url) { NSWorkspace.shared.open(url) } } label: { action("OPEN") }
                    Button { copy(visit.url) } label: { action("COPY LINK") }
                }
                .buttonStyle(OutlineButtonStyle(radius: 10))
                if let excerpt = visit.excerpt {
                    Text("MATCHED").label().padding(.top, 10)
                    Text(VisitRow.excerpt(excerpt) { $0.foregroundColor = Theme.pink })
                        .font(Theme.font(12)).foregroundStyle(Theme.fg).textSelection(.enabled)
                }
                switch page {
                case .loading: Text("LOADING PAGE TEXT…").label().padding(.top, 10)
                case .none: Text("NO TEXT KEPT FOR THIS PAGE").label().padding(.top, 10)
                case .failed(let why): Text(why).font(Theme.font(10)).foregroundStyle(Theme.pink).padding(.top, 10)
                case .text(let p):
                    Text("PAGE TEXT · \(p.chars.formatted()) CHARACTERS" + (parseISO(p.captured_at).map { " · READ \($0.dayLabel) \($0.clock)" } ?? "")).label()
                        .padding(.top, 10)
                    Text(p.text).font(Theme.font(12)).foregroundStyle(Theme.fg).lineSpacing(3).textSelection(.enabled)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: visit.url) {
            page = .loading
            do {
                let found = try await VisitRow.pageText(url: visit.url)
                guard !Task.isCancelled else { return }
                page = found.map(Loaded.text) ?? .none
            } catch is CancellationError {
            } catch let e as URLError where e.code == .cancelled {
            } catch {
                page = .failed(error.localizedDescription)
            }
        }
    }
}
