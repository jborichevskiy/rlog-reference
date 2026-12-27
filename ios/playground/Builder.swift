import Foundation
import Observation

/// One question to the builder and what came of it, as the agent's server folds it.
nonisolated struct Turn: Codable, Sendable {
    struct Step: Codable, Sendable { let tool: String }
    let question: String
    let steps: [Step]
    let answer: String
    /// done · stopped · failed · working
    let state: String
    let asked_at: String?
    var asked: Date? { asked_at.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) } }
}

/// One request answered three ways at once (agent/src/core/agent.ts, "Takes"). Each take is a
/// whole copy of the site; the app shows one at a time and keeps one.
nonisolated struct TakeSet: Codable, Sendable {
    struct Take: Codable, Identifiable, Sendable {
        let name: String
        let state: String
        let steps: Int
        let answer: String
        var id: String { name }
    }
    let text: String
    let takes: [Take]
    var working: Bool { takes.contains { $0.state == "working" } }
}

/// Something on the page the user picked to talk about (POINT in the chat, then a tap).
nonisolated struct Pointing: Sendable {
    /// For the builder: the page, the element, where it sits and the text it showed.
    let note: String
    /// For the screen: the element in a few words.
    let label: String
    /// Where it is, in the web view's coordinates.
    let rect: CGRect
}

/// A recorded state of the site: one per finished turn.
nonisolated struct Revision: Codable, Identifiable, Sendable {
    let rev: String
    let time: String
    let message: String
    var id: String { rev }
    var date: Date? { try? Date.ISO8601FormatStyle().parse(time) }
}

/// The agent's API on the Mac mini (agent/src/server.ts), as far as the playground uses it.
nonisolated struct AgentAPI: Sendable {
    let base: URL
    let token: String

    struct Failure: LocalizedError { let errorDescription: String? }

    private func request(_ path: String, body: [String: String]? = nil) throws -> URLRequest {
        var req = URLRequest(url: base.appending(path: path))
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return req
    }

    private static func check(_ response: URLResponse, _ body: String = "") throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure(errorDescription: "The agent answered \(status). \(body.prefix(200))") }
    }

    func call<T: Decodable>(_ path: String, body: [String: String]? = nil) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request(path, body: body))
        try Self.check(response, String(decoding: data, as: UTF8.self))
        return try JSONDecoder().decode(T.self, from: data)
    }

    struct Event: Decodable, Sendable {
        struct Block: Decodable, Sendable {
            let type: String
            let name: String?
        }
        struct Message: Decodable, Sendable {
            let blocks: [Block]
            enum CodingKeys: String, CodingKey { case content }
            init(from decoder: Decoder) throws {
                blocks = (try? decoder.container(keyedBy: CodingKeys.self).decode([Block].self, forKey: .content)) ?? []
            }
        }
        struct Change: Decodable, Sendable { let message: Message? }
        struct Loose: Decodable, Sendable {
            let string: String?
            init(from decoder: Decoder) throws { string = try? decoder.singleValueContainer().decode(String.self) }
        }
        let type: String
        let status: String?
        let toolName: String?
        let args: [String: Loose]?
        let message: Message?
        let changes: [Change]?

        /// What the builder is doing as of this event, in a few words; nil when it doesn't say.
        var activity: String? {
            if type == "tool_execution_start" { return Self.verb(toolName, path: args?["path"]?.string) }
            guard type == "message_start" || type == "message_update",
                  let last = (changes?.last?.message ?? message)?.blocks.last else { return nil }
            switch last.type {
            case "thinking": return "thinking"
            case "toolCall": return Self.verb(last.name, path: nil)
            default: return "writing its reply"
            }
        }

        private static func verb(_ tool: String?, path: String?) -> String {
            let file = path.map { " \($0)" } ?? " a file"
            switch tool {
            case "site_write": return "writing\(file)"
            case "site_edit": return "editing\(file)"
            case "site_read": return "reading\(file)"
            case "site_delete": return "deleting\(file)"
            case "site_list": return "looking at the files"
            case "data_get": return "looking at the data"
            default: return "working"
            }
        }
    }

    /// The conversation's events as they happen. Returns once the server is watching.
    func events(_ convo: String) async throws -> AsyncThrowingStream<Event, Error> {
        var req = try request("api/convos/\(convo)/events")
        req.timeoutInterval = 90 // the server pings every 25 s
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try Self.check(response)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines where line.hasPrefix("data: ") {
                        if let event = try? JSONDecoder().decode(Event.self, from: Data(line.dropFirst(6).utf8)) { continuation.yield(event) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The conversation with the builder, and the site's history. Lives as long as the app, so a
/// turn keeps going with the sheet closed and the page reloads when it ends.
@Observable
final class Builder {
    var turns: [Turn] = []
    var revisions: [Revision] = []
    var working = false
    /// What it is doing right now ("editing apps/trail/app.js"), while working.
    var activity = ""
    var problem: String?
    /// The three takes, while they are open.
    var takes: TakeSet?
    /// The take on screen (a, b or c); nil for the site as it is.
    var showing: String?
    /// Attached to the next message.
    var pointing: Pointing?
    /// Whether the builder's model reads images; then a picture of the page can go with a message.
    private(set) var sees = false
    /// His choice, in the chat: send the picture or not.
    var showPage = true
    /// A picture of the page, and the errors it has thrown; set by the app.
    @ObservationIgnored var snapshot: () async -> String? = { nil }
    @ObservationIgnored var pageErrors: () -> [String] = { [] }
    /// Called when the site may have changed.
    @ObservationIgnored var changed: () -> Void = {}
    /// Shows one take's copy of the site, or the site itself for nil.
    @ObservationIgnored var show: (String?) -> Void = { _ in }
    @ObservationIgnored private var polling: Task<Void, Never>?

    @ObservationIgnored private let api = Config.agentURL.map { AgentAPI(base: $0, token: Config.agentToken) }
    @ObservationIgnored private var watching: Task<Void, Never>?
    private var convo: String? {
        get { UserDefaults.standard.string(forKey: "convo") }
        set { UserDefaults.standard.set(newValue, forKey: "convo") }
    }

    private struct Created: Decodable { let id: String }
    private struct Restored: Decodable { let rev: String? }
    private struct OK: Decodable {}
    private struct Health: Decodable {
        struct Build: Decodable { let images: Bool }
        let build: Build?
    }

    private func attempt(_ work: (AgentAPI) async throws -> Void) async {
        guard let api else { problem = "No agent address. Set PI_SERVER_URL in agent/.env and rebuild."; return }
        do {
            try await work(api)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Loads the conversation and the history; picks up a turn that is still running.
    func refresh() async {
        await attempt { api in
            revisions = try await api.call("api/site/revisions")
            if let health: Health = try? await api.call("api/health") { sees = health.build?.images ?? false }
            takes = try await api.call("api/site/takes")
            if takes == nil, showing != nil { look(nil) }
            if takes?.working == true { poll(api) }
            guard let convo else { return }
            do {
                turns = try await api.call("api/convos/\(convo)/turns")
            } catch {
                // The conversation is gone (another server, a wiped database): start over.
                self.convo = nil
                turns = []
                return
            }
            working = turns.last?.state == "working"
            if working { try await watch(api, convo) }
        }
    }

    func send(_ said: String) async {
        var text = pointing.map { "\($0.note)\n\(said)" } ?? said
        pointing = nil
        let errors = pageErrors()
        if !errors.isEmpty { text = "[Errors the page has thrown since it last changed:\n\(errors.map { "- \($0)" }.joined(separator: "\n"))]\n\(text)" }
        let image = sees && showPage ? await snapshot() : nil
        activity = ""
        await attempt { api in
            if convo == nil {
                let made: Created = try await api.call("api/convos", body: ["title": "playground", "mode": "build"])
                convo = made.id
            }
            try await watch(api, convo!)
            working = true
            var body = ["text": text, "time_zone": TimeZone.current.identifier]
            if let image { body["image"] = image }
            let _: OK = try await api.call("api/convos/\(convo!)/messages", body: body)
            turns = try await api.call("api/convos/\(convo!)/turns")
        }
        if problem != nil { working = false }
    }

    func stop() async {
        await attempt { api in
            guard let convo else { return }
            let _: OK = try await api.call("api/convos/\(convo)/abort", body: [:])
        }
    }

    // MARK: Three takes

    func sendTakes(_ text: String) async {
        await attempt { api in
            takes = try await api.call("api/site/takes", body: ["text": text])
            poll(api)
        }
    }

    func look(_ name: String?) {
        showing = name
        show(name)
    }

    /// Makes the take on screen the site and throws the other two away.
    func keep() async {
        guard let showing else { return }
        await attempt { api in
            let _: Restored = try await api.call("api/site/takes/keep", body: ["take": showing])
            closeTakes()
            revisions = try await api.call("api/site/revisions")
        }
    }

    func drop() async {
        await attempt { api in
            let _: OK = try await api.call("api/site/takes/drop", body: [:])
            closeTakes()
        }
    }

    private func closeTakes() {
        polling?.cancel()
        polling = nil
        takes = nil
        look(nil)
    }

    /// Asks how the takes are getting on until all three have finished.
    private func poll(_ api: AgentAPI) {
        guard polling == nil else { return }
        polling = Task {
            defer { polling = nil }
            while !Task.isCancelled, takes?.working == true {
                try? await Task.sleep(for: .seconds(2))
                if let now: TakeSet? = try? await api.call("api/site/takes"), !Task.isCancelled { takes = now }
            }
            // The first look at a finished take shows it as it ended up.
            if !Task.isCancelled, let showing { show(showing) }
        }
    }

    /// Forget the conversation; the next message starts a new one. The site stays as it is.
    func startOver() {
        watching?.cancel()
        watching = nil
        convo = nil
        turns = []
        working = false
    }

    func restore(_ revision: Revision) async {
        await attempt { api in
            let _: Restored = try await api.call("api/site/restore", body: ["rev": revision.rev])
            revisions = try await api.call("api/site/revisions")
            changed()
        }
    }

    /// Puts the site's chat page back as it shipped, as a revision.
    func resetChat() async {
        await attempt { api in
            let _: Restored = try await api.call("api/site/chat/reset", body: [:])
            revisions = try await api.call("api/site/revisions")
        }
    }

    /// Follows the conversation until its turn settles. One watcher at a time.
    private func watch(_ api: AgentAPI, _ convo: String) async throws {
        guard watching == nil else { return }
        let events = try await api.events(convo)
        watching = Task {
            defer { watching = nil }
            do {
                for try await event in events {
                    if let now = event.activity { activity = now }
                    guard ["message_end", "tool_execution_end", "settled", "task_failed"].contains(event.type) else { continue }
                    if let now: [Turn] = try? await api.call("api/convos/\(convo)/turns") { turns = now }
                    if event.type == "settled" {
                        working = false
                        if let now: [Revision] = try? await api.call("api/site/revisions") { revisions = now }
                        changed()
                        return
                    }
                }
            } catch {}
            // The stream ended without a result (the network dropped): find out where things stand.
            if !Task.isCancelled { await refresh() }
        }
    }
}
