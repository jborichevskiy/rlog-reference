import SwiftUI

/// What the Ask pane shows: a new conversation (a fresh one each time), or a past one.
enum AskSelection: Hashable {
    case new(UUID = UUID())
    case conversation(String)

    static var new: AskSelection { .new(UUID()) }
}

/// Past conversations with the agent on the Mac mini, most recent first.
struct ConvoList: View {
    @Binding var selection: AskSelection
    @Environment(MacModel.self) private var model
    @State private var convos: [AgentConvo] = []
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Button { selection = .new } label: { Text("+ NEW QUESTION").frame(maxWidth: .infinity) }
                    .buttonStyle(ChunkyButtonStyle(height: 36, fontSize: 11))
                    .padding(.bottom, 6)
                if let error {
                    Text(error).font(Theme.font(12)).foregroundStyle(Theme.pink)
                } else if AgentClient.configured == nil {
                    Text("Set the agent's URL in Settings (⌘,).").font(Theme.font(12)).foregroundStyle(Theme.muted)
                }
                HStack(spacing: 8) {
                    Text("ASKED").label()
                    Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                }
                ForEach(convos) { c in
                    AskRow(convo: c)
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Theme.fg, lineWidth: selection == .conversation(c.id) ? 1.5 : 0))
                        .onTapGesture { selection = .conversation(c.id) }
                }
            }
            .padding(16)
        }
        .background(Theme.bg)
        .task(id: model.askRevision) { await load() }
    }

    private func load() async {
        guard let client = AgentClient.configured else { return }
        do {
            convos = try await client.convos()
            error = nil
        } catch {
            self.error = "Couldn't reach the agent: \(error.localizedDescription)"
        }
    }
}

/// A conversation: its turns (shared with the phone's Ask screen), and a field for the
/// next question. A chip opens the capture it points at (`onOpen`).
struct MacAskView: View {
    @Binding var selection: AskSelection
    let onOpen: (Capture) -> Void
    @Environment(MacModel.self) private var model
    @State private var session: AgentSession?
    @State private var loadError: String?
    @State private var question = ""
    @State private var workshop = false
    @State private var sources: [String: CaptureSummary] = [:]
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        if let session, !session.turns.isEmpty {
                            ForEach(session.turns) { turn in
                                TurnView(turn: turn, sources: sources) { s, muted in
                                    Button { onOpen(s.capture) } label: { CaptureChipLabel(summary: s, muted: muted) }
                                        .buttonStyle(.plain)
                                        .help("Open this source")
                                }
                                .id(turn.id)
                            }
                        } else if let loadError {
                            Text(loadError).font(Theme.font(12)).foregroundStyle(Theme.pink)
                        } else if case .conversation = selection {
                            WorkingMark()
                        } else {
                            intro
                        }
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: session?.turns.count) {
                    if let last = session?.turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
                }
            }
            field
        }
        .onChange(of: session?.working) { was, now in
            // A turn finished, or a new conversation got its id: the list should show it.
            if was == true && now == false { model.askRevision += 1 }
        }
        .task { await start() }
        .task(id: refKey) { await loadSources() }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle(text: "Ask")
            Text("Questions go to the agent on the Mac mini, which reads synced notes and captures. Tap a source to open it.")
                .font(Theme.font(13)).lineSpacing(4).foregroundStyle(Theme.muted)
            Toggle(isOn: $workshop) {
                Text("Workshop: the agent can also write files and run commands on the Mac mini.")
                    .font(Theme.font(12))
            }
            .toggleStyle(.checkbox)
        }
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask", text: $question, prompt: Text(session?.turns.isEmpty == false ? "Follow up…" : "Ask about notes and captures…")
                .foregroundStyle(Theme.muted), axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.font(14))
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(send)
                .padding(.vertical, 12)
            if session?.working == true {
                Button("STOP") { session?.stop() }
                    .buttonStyle(ChunkyButtonStyle(fill: Theme.pink, text: Theme.ink, height: 36, fontSize: 11))
                    .frame(width: 72)
                    .padding(.bottom, 6)
            } else {
                Button("ASK ↵", action: send)
                    .buttonStyle(ChunkyButtonStyle(height: 36, fontSize: 11))
                    .frame(width: 80)
                    .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .padding(.bottom, 6)
            }
        }
        .padding(.leading, 16).padding(.trailing, 6)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.fg, lineWidth: 1.5))
        .frame(maxWidth: 760)
        .padding(20)
        .frame(maxWidth: .infinity)
        .onAppear { focused = true }
    }

    private func start() async {
        guard let client = AgentClient.configured else {
            loadError = "Set the agent's URL in Settings (⌘,)."
            return
        }
        switch selection {
        case .new:
            break // the session starts with the first question
        case .conversation(let id):
            do {
                session = AgentSession(client: client, convoID: id, turns: try await client.turns(id))
            } catch {
                loadError = "Couldn't load this conversation: \(error.localizedDescription)"
            }
        }
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, session?.working != true, let client = AgentClient.configured else { return }
        question = ""
        let s = session ?? AgentSession(client: client, mode: workshop ? .workshop : .search)
        session = s
        s.ask(q)
    }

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
            model.lastError = error.localizedDescription
        }
    }
}
