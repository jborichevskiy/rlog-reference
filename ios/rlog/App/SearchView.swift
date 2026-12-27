import GRDB
import SwiftUI

/// Full-text search over this phone’s notes and captures, updated as you type
/// from the second character on. Return puts the keyboard away. A result opens the entry
/// on top of this screen, so coming back keeps the query, results and scroll position.
/// ASK hands the query to the agent on the Mac mini: a button in the field while typing,
/// a full row once the keyboard is down.
/// Before you type, past asks are listed; one opens that conversation.
/// Browsing history stays out of the results: BROWSING at the top opens it whole, and with
/// the keyboard down a WEB row says how many pages match and opens them.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var hits: [CaptureSummary] = []
    @FocusState private var focused: Bool
    /// Nil until checked; only checked when an agent is set up.
    @State private var agentOnline: Bool?
    /// Past conversations with the agent, most recent first.
    @State private var asks: [AgentConvo] = []
    /// Pages in the browsing history that match, counted up to `webCap`; nil when the hub
    /// hasn't answered.
    @State private var webMatches: Int?
    static let webCap = 200

    static let minLength = 2
    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool { trimmed.count >= Self.minLength }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                BackLink()
                Spacer()
                NavigationLink(value: HomeView.Route.browsing("")) {
                    Text("BROWSING →").font(Theme.font(12, .medium)).tracking(1.4)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                .accessibilityLabel("Browsing history")
            }
            // Few results sit just above the field; many scroll from the top.
            GeometryReader { geo in
                ScrollView {
                    results
                        .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .bottomLeading)
                }
                .scrollDismissesKeyboard(.immediately)
            }
            if focused && ready {
                HStack {
                    Text("\(hits.count) MATCH\(hits.count == 1 ? "" : "ES")").label()
                    Spacer()
                    Text("↵ DONE").label()
                }
                .padding(.horizontal, 2)
            }
            if !focused && ready && webMatches != 0 { webRow }
            if !focused && ready && AgentClient.configured != nil { askRow }
            field
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            #if DEBUG
            // Screenshot hook: `-rlogQuery drill` alongside `-rlogScreen search`.
            if query.isEmpty, let q = UserDefaults.standard.string(forKey: "rlogQuery") {
                query = q
                return
            }
            #endif
            // Coming back from a result shows the results, keyboard down; tap the field to type.
            focused = query.isEmpty
        }
        .task {
            guard let client = AgentClient.configured else { return }
            do {
                // Also tells us it's reachable.
                asks = Array(try await client.convos(timeout: 4).prefix(20))
                agentOnline = true
            } catch {
                agentOnline = false
            }
        }
        .task(id: trimmed) {
            // Counted on the hub once the typing pauses; unknown if it can't be reached.
            webMatches = nil
            guard ready, (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            webMatches = try? await VisitRow.collapsed(VisitRow.load(query: trimmed, limit: Self.webCap)).count
        }
        .task(id: trimmed) {
            guard ready else { hits = []; return }
            let q = trimmed
            let observation = ValueObservation.tracking { db in try AppDatabase.search(db, q, includeNotes: true) }
            do {
                for try await value in observation.values(in: model.db.writer) { hits = value }
            } catch {
                model.show(error)
            }
        }
    }

    /// "WEB · 12 pages match": opens the browsing history on this search.
    private var webRow: some View {
        NavigationLink(value: HomeView.Route.browsing(trimmed)) {
            HStack(spacing: 12) {
                Text("WEB").font(Theme.font(10, .bold)).tracking(1.2)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.fg, lineWidth: 1))
                Text(webMatches.map { "\($0)\($0 == Self.webCap ? "+" : "") page\($0 == 1 ? "" : "s") visited" } ?? "pages visited")
                    .font(Theme.font(13)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("→").font(Theme.font(16)).accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.fg, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var results: some View {
        if !ready {
            VStack(alignment: .leading, spacing: 24) {
                if !asks.isEmpty { pastAsks }
                Text("What are you looking for?")
                    .font(Theme.font(22, .medium))
                    .padding(.bottom, 8)
            }
        } else if hits.isEmpty {
            Text("No matches.")
                .font(Theme.font(13)).foregroundStyle(Theme.muted)
                .padding(.bottom, 8)
        } else {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(hits) { s in
                    NavigationLink(value: HomeView.Route.entry(s.capture)) {
                        SearchRow(summary: s, query: trimmed)
                    }
                    .buttonStyle(.plain)
                    // Put the keyboard away before the push. If the field is still first
                    // responder when the result opens, UIKit re-focuses it on the way back
                    // and the keyboard covers the field and results.
                    .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
                    // The one still being captured is open full-screen already.
                    .disabled(s.capture.status != .done)
                }
            }
            .padding(.bottom, 4)
        }
    }

    private var pastAsks: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("ASKED").label()
                Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
            }
            ForEach(asks) { convo in
                NavigationLink(value: HomeView.Route.ask(.conversation(id: convo.id))) {
                    AskRow(convo: convo)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
            }
        }
    }

    private func dismissKeyboard() {
        focused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// "dig deeper on “…”": opens the conversation. Dimmed when the Mac mini can't be reached.
    @ViewBuilder private var askRow: some View {
        let offline = agentOnline == false
        NavigationLink(value: HomeView.Route.ask(.question(trimmed))) {
            HStack(spacing: 12) {
                askChip(offline: offline)
                Text("dig deeper on “\(trimmed)”")
                    .font(Theme.font(13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if offline {
                    Text("OFFLINE").font(Theme.font(10)).tracking(1.2)
                } else {
                    Text("→").font(Theme.font(16)).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.fg, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .disabled(offline)
        .opacity(offline ? 0.4 : 1)
        .accessibilityHint(offline ? "The Mac mini can't be reached" : "Asks the agent on the Mac mini")
    }

    /// The ASK mark: solid when the agent can be reached, outlined when it can't.
    private func askChip(offline: Bool) -> some View {
        Text("ASK")
            .font(Theme.font(10, .bold)).tracking(1.2)
            .foregroundStyle(offline ? Theme.fg : Theme.onSolid)
            .padding(.horizontal, offline ? 6 : 7).padding(.vertical, offline ? 3 : 4)
            .background(offline ? .clear : Theme.solid, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.fg, lineWidth: offline ? 1 : 0))
    }

    /// ASK inside the field while typing: the same ask as the row, without putting the
    /// keyboard away first.
    @ViewBuilder private var askButton: some View {
        let offline = agentOnline == false
        NavigationLink(value: HomeView.Route.ask(.question(trimmed))) {
            askChip(offline: offline)
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Keyboard away before the push, as for results, or it comes back over the field.
        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
        .disabled(offline)
        .opacity(offline ? 0.4 : 1)
        .accessibilityLabel("Ask about “\(trimmed)”")
        .accessibilityHint(offline ? "The Mac mini can't be reached" : "Asks the agent on the Mac mini")
    }

    private var field: some View {
        HStack(spacing: 10) {
            PixelIcon.search
            TextField("Search notes and captures", text: $query,
                      prompt: Text("Search notes and captures…").foregroundStyle(Theme.muted))
                .font(Theme.font(15))
                .focused($focused)
                .submitLabel(.done)
                .onSubmit { focused = false }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button {
                    query = ""
                    focused = true
                } label: {
                    Text("×").font(Theme.font(20)).foregroundStyle(Theme.muted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Clear")
            }
            if focused && ready && AgentClient.configured != nil { askButton }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 56)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.fg, lineWidth: 1.5))
    }
}
