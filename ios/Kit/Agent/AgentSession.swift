import Foundation
import Observation

/// One question and what the agent did with it.
nonisolated struct AgentTurn: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable { case working, done, stopped, failed(String) }

    struct Step: Equatable, Sendable {
        let callID: String
        let tool: String
        let detail: String?
        var finished = false

        /// "searched “drill*”" when finished, "searching “drill*”" while running.
        var text: String {
            let (doing, did): (String, String) = switch tool {
            case "rlog_search": ("searching", "searched")
            case "rlog_read": ("reading logs", "read logs")
            case "rlog_visits": ("checking browsing", "checked browsing")
            case "rlog_look": ("looking at a photo", "looked at a photo")
            case "sql": ("querying", "queried")
            default: (tool, tool)
            }
            let verb = finished ? did : doing
            return detail.map { "\(verb) “\($0)”" } ?? verb
        }
    }

    let id = UUID()
    let question: String
    var steps: [Step] = []
    var answer = ""
    var state = State.working

    /// What the collapsed steps line says: the current step while working, a count after.
    var stepsLabel: String {
        if state == .working {
            guard let step = steps.last(where: { !$0.finished }) else { return "THINKING…" }
            return step.text.uppercased() + "…"
        }
        return "\(steps.count) STEP\(steps.count == 1 ? "" : "S")"
    }

    /// Applies one event from the stream. `blocks` is the text of the assistant message
    /// being streamed, one entry per content block, carried between events.
    mutating func apply(_ e: AgentEvent, blocks: inout [String]) {
        switch e.type {
        case "message_start":
            guard let m = e.message, m.role == "assistant" else { return }
            blocks = m.blocks.map { $0.type == "text" ? ($0.text ?? "") : "" }
            showStreaming(blocks)
        case "message_update":
            for ch in e.changes ?? [] {
                if ch.type == "message", let m = ch.message {
                    blocks = m.blocks.map { $0.type == "text" ? ($0.text ?? "") : "" }
                    continue
                }
                guard let i = ch.contentIndex, i >= 0 else { continue }
                while blocks.count <= i { blocks.append("") }
                if ch.type == "text_delta", let d = ch.delta {
                    blocks[i] += d
                } else if let b = ch.block {
                    blocks[i] = b.type == "text" ? (b.text ?? "") : ""
                }
            }
            showStreaming(blocks)
        case "message_end":
            guard let m = e.entry?.model?.first, m.role == "assistant" else { return }
            blocks = []
            let text = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { answer = text }
        case "tool_execution_start":
            guard let call = e.toolCallId, let tool = e.toolName else { return }
            steps.append(Step(callID: call, tool: tool, detail: Self.detail(tool, e.args)))
        case "tool_execution_end":
            if let i = steps.firstIndex(where: { $0.callID == e.toolCallId }) { steps[i].finished = true }
        case "task_failed":
            if state == .working { state = .failed("The agent hit an error.") }
        case "settled":
            for i in steps.indices { steps[i].finished = true }
            guard state == .working else { return }
            state = e.status == "done" ? .done : .failed(e.reason ?? e.status ?? "Didn't finish.")
        default:
            break
        }
    }

    /// The streamed text replaces the answer once there is some. Text the model wrote
    /// before a tool call gets replaced by the final answer later.
    private mutating func showStreaming(_ blocks: [String]) {
        let text = blocks.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { answer = text }
    }

    private static func detail(_ tool: String, _ args: [String: JSONValue]?) -> String? {
        guard tool == "rlog_search" || tool == "rlog_visits", let q = args?["query"]?.string else { return nil }
        return q.count > 40 ? String(q.prefix(40)) + "…" : q
    }
}

nonisolated extension AgentTurn {
    /// A turn as `GET /api/convos/:id/turns` returns it.
    struct Record: Decodable, Sendable {
        struct Step: Decodable, Sendable { let id: String; let tool: String; let detail: String? }
        let question: String
        let steps: [Step]
        let answer: String
        /// done · stopped · failed · working
        let state: String
    }

    init(_ r: Record) {
        let state: State = switch r.state {
        case "done": .done
        case "failed": .failed("The agent hit an error.")
        case "working": .working
        default: .stopped
        }
        self.init(question: r.question,
                  steps: r.steps.map { Step(callID: $0.id, tool: $0.tool, detail: $0.detail, finished: state != .working) },
                  answer: r.answer, state: state)
    }
}

/// A conversation with the agent: the first ask creates it on the server, follow-ups go
/// into it. The event stream stays open as long as this object lives; `AskNotifier` holds
/// it while a turn is running, so the answer still arrives after its screen is gone.
@Observable
final class AgentSession {
    private(set) var turns: [AgentTurn] = []
    /// Couldn't reach the server, or the stream dropped.
    private(set) var connectionError: String?
    /// The conversation on the server, once the first ask has created it.
    var id: String? { convoID }

    var working: Bool { turns.last?.state == .working }

    @ObservationIgnored private let client: AgentClient
    private var convoID: String?
    @ObservationIgnored private var stream: StreamHandle?
    @ObservationIgnored private var blocks: [String] = []

    @ObservationIgnored private let mode: AgentClient.Mode

    init(client: AgentClient, mode: AgentClient.Mode = .search) {
        self.client = client
        self.mode = mode
    }

    /// Picks up a conversation from the list. If its last turn is still running, it
    /// starts watching right away so the answer arrives.
    init(client: AgentClient, convoID: String, turns: [AgentTurn]) {
        self.client = client
        self.mode = .search // already set on the server
        self.convoID = convoID
        self.turns = turns
        if working {
            AskNotifier.shared.began(self)
            Task { do { try await listen(convoID) } catch { fail(error.localizedDescription) } }
        }
    }

    func ask(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !working else { return }
        turns.append(AgentTurn(question: q))
        connectionError = nil
        AskNotifier.shared.began(self)
        Task { await submit(q) }
    }

    func stop() {
        guard working, let convoID else { return }
        turns[turns.count - 1].state = .stopped
        AskNotifier.shared.release(self)
        Task { try? await client.abort(convoID) }
    }

    private func submit(_ q: String) async {
        do {
            if convoID == nil {
                let id = try await client.createConvo(title: String(q.prefix(60)), mode: mode)
                try await listen(id)
                convoID = id
            } else if stream == nil {
                // A conversation opened from the list: watch it before the follow-up goes in.
                try await listen(convoID!)
            }
            try await client.send(convoID!, text: q)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func listen(_ id: String) async throws {
        let events = try await client.events(id)
        let task = Task { [weak self] in
            do {
                for try await e in events {
                    guard let self else { return }
                    self.apply(e)
                }
                self?.fail("The Mac mini closed the connection.")
            } catch {
                if !Task.isCancelled { self?.fail(error.localizedDescription) }
            }
        }
        stream = StreamHandle(task: task)
    }

    private func apply(_ e: AgentEvent) {
        guard !turns.isEmpty else { return }
        let was = working
        turns[turns.count - 1].apply(e, blocks: &blocks)
        if was && !working { AskNotifier.shared.finished(self, turn: turns[turns.count - 1]) }
    }

    private func fail(_ message: String) {
        Log.event("ask", "failed: \(message)")
        connectionError = message
        guard working else { return }
        turns[turns.count - 1].state = .failed(message)
        AskNotifier.shared.finished(self, turn: turns[turns.count - 1])
    }
}

/// Cancels the stream when the session goes away (the screen was popped).
private final class StreamHandle: Sendable {
    let task: Task<Void, Never>
    init(task: Task<Void, Never>) { self.task = task }
    deinit { task.cancel() }
}
