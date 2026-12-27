import GRDB
import SwiftUI

/// ⌘K: one field over the window that searches the text of every capture and note, like
/// Search on the phone. Matches in a title come first, then matches in the text, each newest
/// first. Arrows move, Return opens, Esc closes. Holding Option while opening asks for a
/// note in a window of its own.
struct SearchPalette: View {
    @Binding var shown: Bool
    /// The second argument is whether Option was held.
    let open: (Capture, Bool) -> Void
    @Environment(MacModel.self) private var model
    @State private var query = ""
    @State private var results: [CaptureSummary] = []
    /// The query `results` answers, so a stale list is never offered for a new one.
    @State private var answered = ""
    @State private var index = 0
    @FocusState private var typing: Bool

    private var term: String { query.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.25).ignoresSafeArea()
                .onTapGesture { shown = false }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                    TextField("Search captures and notes", text: $query)
                        .textFieldStyle(.plain)
                        .font(Theme.font(16))
                        .focused($typing)
                        .onSubmit { pick() }
                }
                .padding(16)
                if term.count >= 2, answered == term {
                    Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                    list
                }
            }
            .frame(maxWidth: 640)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.fg, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.3), radius: 30, y: 12)
            .padding(.horizontal, 40)
            .padding(.top, 70)
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.escape) { shown = false; return .handled }
            // Option-Return would otherwise put a line break in the field instead of submitting.
            .onKeyPress(keys: [.return]) { press in
                guard press.modifiers.contains(.option) else { return .ignored }
                pick(apart: true)
                return .handled
            }
        }
        // Esc closes on the first press wherever the focus is: the field can lose it to a click.
        .background {
            Button("Close") { shown = false }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
        }
        .foregroundStyle(Theme.fg)
        .onAppear {
            typing = true
            // The window may still be handing focus around when this appears; ask again once it settles.
            DispatchQueue.main.async { typing = true }
        }
        .task(id: term) { await search(term) }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if results.isEmpty {
                        Text("No matches.").font(Theme.font(13)).foregroundStyle(Theme.muted).padding(10)
                    }
                    ForEach(Array(results.enumerated()), id: \.element.id) { i, s in
                        SearchRow(summary: s, query: term)
                            .padding(10)
                            .background(i == index ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                            .onTapGesture { open(s.capture, NSEvent.modifierFlags.contains(.option)) }
                            .id(s.id)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 460)
            .onChange(of: index) { if results.indices.contains(index) { proxy.scrollTo(results[index].id) } }
        }
    }

    private func pick(apart: Bool = false) {
        guard answered == term, results.indices.contains(index) else { return }
        open(results[index].capture, apart)
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !results.isEmpty else { return .ignored }
        index = max(0, min(results.count - 1, index + step))
        return .handled
    }

    /// Results whose title (or daily date) has every word of the query, then the rest, each in the order given.
    static func titlesFirst(_ found: [CaptureSummary], query: String) -> [CaptureSummary] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        func inTitle(_ c: Capture) -> Bool {
            let heading = [c.title, c.dailyDate].compactMap { $0 }.joined(separator: " ")
            return !heading.isEmpty && words.allSatisfy { heading.localizedCaseInsensitiveContains($0) }
        }
        return found.filter { inTitle($0.capture) } + found.filter { !inTitle($0.capture) }
    }

    private func search(_ q: String) async {
        guard q.count >= 2 else { return }
        // Let fast typing settle before asking.
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        let observation = ValueObservation.tracking { db in try AppDatabase.search(db, q, includeNotes: true) }
        do {
            for try await value in observation.values(in: model.db.writer) {
                if answered != q { index = 0 }
                results = Self.titlesFirst(value, query: q)
                answered = q
            }
        } catch {
            if !Task.isCancelled { model.lastError = error.localizedDescription }
        }
    }
}
