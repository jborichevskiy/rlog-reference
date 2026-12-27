import Foundation

/// Client for the agent server on the Mac mini (agent/src/server.ts). Conversations live
/// there; the phone starts one per ask, sends messages and streams the events back.
nonisolated struct AgentClient: Sendable {
    let baseURL: URL
    /// Empty for a local server started without PI_SERVER_TOKEN.
    let token: String
    var session: URLSession = .shared

    /// From Settings, or nil when no agent is set up.
    static var configured: AgentClient? {
        SyncSettings.agentURL.map { AgentClient(baseURL: $0, token: SyncSettings.agentToken) }
    }

    /// Reachable and authorized (the list needs the token; /api/health doesn't).
    func check(timeout: TimeInterval = 4) async throws {
        _ = try await call("api/convos", timeout: timeout)
    }

    /// `search` reads the logs; `workshop` also gets a database of its own to build in.
    enum Mode: String, Sendable { case search, workshop }

    func createConvo(title: String, mode: Mode = .search) async throws -> String {
        struct Convo: Decodable { let id: String }
        let data = try await call("api/convos", body: ["title": title, "mode": mode.rawValue])
        return try JSONDecoder().decode(Convo.self, from: data).id
    }

    /// Conversations that have been asked something, most recent first.
    func convos(timeout: TimeInterval = 20) async throws -> [AgentConvo] {
        let data = try await call("api/convos", timeout: timeout)
        return try JSONDecoder().decode([AgentConvo].self, from: data)
            .filter { $0.updatedAt != nil }
            .sorted { $0.updatedAt! > $1.updatedAt! }
    }

    /// A whole conversation, as the server folds it into turns.
    func turns(_ convo: String) async throws -> [AgentTurn] {
        let data = try await call("api/convos/\(convo)/turns")
        return try JSONDecoder().decode([AgentTurn.Record].self, from: data).map(AgentTurn.init)
    }

    /// Returns right away; the answer arrives over `events`.
    func send(_ convo: String, text: String) async throws {
        _ = try await call("api/convos/\(convo)/messages", body: ["text": text, "time_zone": TimeZone.current.identifier])
    }

    func abort(_ convo: String) async throws {
        _ = try await call("api/convos/\(convo)/abort", body: [:])
    }

    /// Opens the event stream. Returns once the server is watching, so a message sent
    /// after this won't miss its first events.
    func events(_ convo: String) async throws -> AsyncThrowingStream<AgentEvent, Error> {
        var req = request("api/convos/\(convo)/events")
        // The server pings every 25 s.
        req.timeoutInterval = 90
        let (bytes, response) = try await session.bytes(for: req)
        try Self.check(response, body: "")
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // One `data:` line per event; comments and pings start with `:`.
                    for try await line in bytes.lines where line.hasPrefix("data: ") {
                        if let event = try? JSONDecoder().decode(AgentEvent.self, from: Data(line.dropFirst(6).utf8)) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Plumbing

    private func request(_ path: String) -> URLRequest {
        var req = URLRequest(url: baseURL.appending(path: path))
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return req
    }

    private func call(_ path: String, body: [String: String]? = nil, timeout: TimeInterval = 20) async throws -> Data {
        var req = request(path)
        req.timeoutInterval = timeout
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await session.data(for: req)
        try Self.check(response, body: String(decoding: data, as: UTF8.self))
        return data
    }

    private static func check(_ response: URLResponse, body: String) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw APIClient.HTTPError(status: status, body: body) }
    }
}

/// A conversation on the Mac mini, as the list shows it.
nonisolated struct AgentConvo: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    /// When it was last asked something (ISO 8601, so it sorts as a string); nil if never.
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, title
        case updatedAt = "updated_at"
    }

    var updated: Date? { updatedAt.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) } }
}

/// The parts of a pi event the phone uses. Everything else is ignored.
nonisolated struct AgentEvent: Decodable, Sendable {
    struct Block: Decodable, Sendable {
        let type: String
        let text: String?
    }

    struct Message: Decodable, Sendable {
        let role: String
        /// A plain string for user messages, blocks otherwise.
        let blocks: [Block]

        enum CodingKeys: String, CodingKey { case role, content }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            role = try c.decode(String.self, forKey: .role)
            if let blocks = try? c.decode([Block].self, forKey: .content) {
                self.blocks = blocks
            } else if let text = try? c.decode(String.self, forKey: .content) {
                blocks = [Block(type: "text", text: text)]
            } else {
                blocks = []
            }
        }

        var text: String { blocks.filter { $0.type == "text" }.compactMap(\.text).joined() }
    }

    struct Change: Decodable, Sendable {
        let type: String
        let contentIndex: Int?
        let delta: String?
        let block: Block?
        let message: Message?
    }

    struct Entry: Decodable, Sendable {
        let model: [Message]?
    }

    let type: String
    let message: Message?
    let changes: [Change]?
    let entry: Entry?
    let toolCallId: String?
    let toolName: String?
    let args: [String: JSONValue]?
    /// On `settled`: "done", or why it didn't finish.
    let status: String?
    let reason: String?
}

/// Just enough JSON to read tool arguments.
nonisolated enum JSONValue: Decodable, Sendable {
    case string(String), number(Double), other

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .string(s) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else { self = .other }
    }

    var string: String? { if case .string(let s) = self { s } else { nil } }
}
