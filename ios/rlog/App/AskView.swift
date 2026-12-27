import GRDB
import SwiftUI

/// How the Ask screen opens: a new question (Search's ASK row), or a past conversation
/// (Search's list of asks), shown whole and continued by follow-ups.
enum AskStart: Hashable {
    case question(String)
    case conversation(id: String)
}

/// A conversation with the agent on the Mac mini. Shows what it's doing (collapsed into
/// one line), then the answer as a list. Each bullet's chips open the captures it came
/// from, looked up on this phone. Follow-ups go into the same conversation.
struct AskView: View {
    let start: AskStart
    @Environment(AppModel.self) private var model
    @State private var session: AgentSession?
    @State private var started = false
    /// A past conversation couldn't be loaded.
    @State private var loadError: String?
    @State private var followUp = ""
    /// Capture id prefix → the capture, for the chips.
    @State private var sources: [String: CaptureSummary] = [:]
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                BackLink()
                Spacer()
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(statusColor).frame(width: 8, height: 8)
                    Text("MAC MINI").label()
                }
                .accessibilityElement(children: .combine)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        ForEach(session?.turns ?? []) { turn in
                            TurnView(turn: turn, sources: sources) { s, muted in chip(s, muted: muted) }
                                .id(turn.id)
                        }
                        if let loadError {
                            Text(loadError).font(Theme.font(12)).lineSpacing(3).foregroundStyle(Theme.pink)
                        } else if session == nil, case .conversation = start {
                            WorkingMark()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
                }
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: session?.turns.count) {
                    if let last = session?.turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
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
            // Once; coming back from a capture keeps the conversation.
            guard !started, let client = AgentClient.configured else { return }
            started = true
            switch start {
            case .question(let question):
                let s = AgentSession(client: client)
                session = s
                s.ask(question)
            case .conversation(let id):
                Task {
                    do {
                        session = AgentSession(client: client, convoID: id, turns: try await client.turns(id))
                    } catch {
                        Log.error("ask", "couldn't load conversation \(id)", error)
                        loadError = "Couldn't load this conversation: \(error.localizedDescription)"
                    }
                }
            }
        }
        .task(id: refKey) { await loadSources() }
    }

    private func chip(_ s: CaptureSummary, muted: Bool) -> some View {
        NavigationLink(value: HomeView.Route.entry(s.capture)) {
            CaptureChipLabel(summary: s, muted: muted)
                // A 44 pt target without spreading the chips apart.
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .padding(.vertical, -8)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { focused = false })
    }

    // MARK: Sources

    private var refKey: [String] {
        (session?.turns ?? []).flatMap { AgentAnswer.refs(in: AgentAnswer.parse($0.answer, streaming: true)) }
    }

    private func loadSources() async {
        let missing = refKey.filter { sources[$0] == nil }
        guard !missing.isEmpty else { return }
        do {
            let found = try await model.db.writer.read { db in try AppDatabase.captures(db, idPrefixes: missing) }
            for s in found { sources[String(s.id.prefix(AgentAnswer.prefixLength))] = s }
        } catch {
            model.show(error)
        }
    }

    // MARK: Field

    private var field: some View {
        HStack(spacing: 10) {
            TextField("Follow up", text: $followUp, prompt: Text("Follow up…").foregroundStyle(Theme.muted))
                .font(Theme.font(15))
                .focused($focused)
                .submitLabel(.send)
                .onSubmit(send)
                .disabled(session == nil)
            if session?.working == true {
                Button("STOP") { session?.stop() }
                    .buttonStyle(ChunkyButtonStyle(fill: Theme.pink, text: Theme.ink, height: 44, fontSize: 11))
                    .frame(width: 72)
            } else {
                Button("ASK ↵", action: send)
                    .buttonStyle(ChunkyButtonStyle(height: 44, fontSize: 11))
                    .frame(width: 80)
                    .disabled(followUp.trimmingCharacters(in: .whitespaces).isEmpty)
                    .opacity(followUp.trimmingCharacters(in: .whitespaces).isEmpty ? 0.4 : 1)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 56)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.fg, lineWidth: 1.5))
    }

    private func send() {
        guard let session, !session.working else { return }
        let q = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        followUp = ""
        focused = false
        session.ask(q)
    }

    private var statusColor: Color {
        guard let session else { return loadError == nil ? Theme.ochre : Theme.pink }
        if session.connectionError != nil { return Theme.pink }
        return session.working ? Theme.ochre : Theme.teal
    }
}
