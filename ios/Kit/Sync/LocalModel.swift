import Foundation

/// A vision model on this machine, served by Ollama. It captions every photo, so none
/// leaves for a hosted model.
nonisolated struct LocalModel: Sendable {
    let baseURL: URL
    let model: String
    var prompt = LocalModelSettings.prompt
    /// Let the model think before it answers: slower, and better. See `LocalModelSettings.thinking`.
    var thinking = LocalModelSettings.thinking
    /// See `LocalModelSettings.format`. Used when not thinking; empty means there's no way to skip it.
    var format = LocalModelSettings.format
    var session: URLSession = .shared

    /// How long Ollama keeps the model in memory after a request. `forever` holds it
    /// until it's unloaded by hand.
    var keepAlive = "10m"
    static let forever = "-1m"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Nil when no local model is set up in Settings.
    static var configured: LocalModel? {
        guard let url = LocalModelSettings.url, case let model = LocalModelSettings.model, !model.isEmpty else { return nil }
        return LocalModel(baseURL: url, model: model)
    }

    /// Whether Ollama answers at all.
    func isUp() async -> Bool {
        var req = URLRequest(url: baseURL.appending(path: "api/version"))
        req.timeoutInterval = 3
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// The models Ollama has, e.g. "inkling-2-mini:latest".
    func installed() async throws -> [String] {
        struct Tags: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        var req = URLRequest(url: baseURL.appending(path: "api/tags"))
        req.timeoutInterval = 10
        let (data, _) = try await session.data(for: req)
        return try JSONDecoder().decode(Tags.self, from: data).models.map(\.name)
    }

    /// Whether the model is in memory right now.
    func isLoaded() async -> Bool {
        struct Running: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        var req = URLRequest(url: baseURL.appending(path: "api/ps"))
        req.timeoutInterval = 3
        guard let (data, _) = try? await session.data(for: req),
              let running = try? JSONDecoder().decode(Running.self, from: data) else { return false }
        return running.models.contains { $0.name == model || $0.name == model + ":latest" }
    }

    /// Loads the model into memory, which can take a while for a big one.
    func load() async throws {
        _ = try await post("api/generate", ["model": model, "keep_alive": keepAlive], timeout: 600)
    }

    /// Frees the model's memory now instead of when `keepAlive` runs out.
    func unload() async {
        _ = try? await post("api/generate", ["model": model, "keep_alive": 0], timeout: 30)
    }

    func describe(_ file: URL) async throws -> String {
        // Large enough that small text stays readable; nothing is uploaded.
        guard let jpeg = ImageFile.jpeg(at: file, maxEdge: 1536, quality: 0.8) else {
            throw Failure(message: "Couldn't read \(file.lastPathComponent)")
        }
        let image = jpeg.base64EncodedString()
        if thinking || format.isEmpty {
            if let text = try await ask(image, raw: false) { return text }
            // Thought until the tokens ran out (a page dense with text can do it). An
            // answer without thinking beats none, when the model has a way to skip it.
            guard !format.isEmpty else {
                throw Failure(message: "\(model) ran out of tokens before answering")
            }
        }
        guard let text = try await ask(image, raw: true) else {
            throw Failure(message: "\(model) returned no caption")
        }
        return text
    }

    /// One request. Nil when the model produced no answer.
    private func ask(_ image: String, raw: Bool) async throws -> String? {
        struct Reply: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
            let response: String?
        }
        var body: [String: Any] = ["model": model, "stream": false, "keep_alive": keepAlive]
        let data: Data
        if raw {
            // The whole prompt as written, with Ollama's marker where the image goes.
            body["raw"] = true
            body["options"] = ["num_predict": 1200, "temperature": 0.2]
            body["prompt"] = format.replacingOccurrences(of: "{image}", with: "[img-0]")
                .replacingOccurrences(of: "{prompt}", with: prompt)
            body["images"] = [image]
            data = try await post("api/generate", body, timeout: 900)
        } else {
            // The model's own template. A thinking model thinks first, at length for a
            // page of text, so leave it plenty of room: thinking counts against the limit.
            body["options"] = ["num_predict": 12000, "temperature": 0.2]
            body["messages"] = [["role": "user", "content": prompt, "images": [image]]]
            data = try await post("api/chat", body, timeout: 1800)
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        let text = Self.clean(reply?.message?.content ?? reply?.response ?? "")
        return text.isEmpty ? nil : text
    }

    /// Drops a thinking model's `<think>…</think>` preamble, if it came through in the text.
    static func clean(_ text: String) -> String {
        var out = text
        while let open = out.range(of: "<think>"), let close = out.range(of: "</think>", range: open.upperBound..<out.endIndex) {
            out.removeSubrange(open.lowerBound..<close.upperBound)
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        // Asked to leave the "Text:" line out when there's nothing to read, a small model
        // often writes "Text: No readable text" anyway. Drop a last line that says only that.
        var lines = out.components(separatedBy: "\n")
        if let last = lines.last, last.wholeMatch(of: noText) != nil {
            lines.removeLast()
            out = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }

    private static var noText: Regex<AnyRegexOutput> { Regex(/\s*text:\s*|\s*(text:\s*)?((there (is|are) )?no (readable |visible |legible )?text( (is )?(visible|present|found))?( in (the|this) (photo|image))?|none|n\/a)\.?\s*/).ignoresCase() }

    private func post(_ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        struct APIError: Decodable { let error: String }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = (try? JSONDecoder().decode(APIError.self, from: data))?.error
                ?? String(decoding: data.prefix(200), as: UTF8.self)
            throw Failure(message: "Ollama \(status): \(detail)")
        }
        return data
    }
}

/// Where the local model is and what to ask it. An empty URL turns it off.
nonisolated enum LocalModelSettings {
    private static var d: UserDefaults { .standard }

    static let defaultURL = "http://localhost:11434"
    static let defaultModel = "inkling-2-mini"
    static let defaultPrompt = """
        Describe this photo in 1-3 sentences for search: objects, setting (indoor/outdoor), brands, products. \
        Then, if the photo has readable text, add a line starting with "Text:" followed by that text exactly \
        as written. If there is no readable text, leave that line out.
        """

    static var urlString: String {
        get { (d.string(forKey: "localModelURL") ?? defaultURL).trimmingCharacters(in: .whitespacesAndNewlines) }
        set { d.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "localModelURL") }
    }

    static var url: URL? {
        var raw = urlString
        while raw.hasSuffix("/") { raw.removeLast() }
        return raw.isEmpty ? nil : URL(string: raw)
    }

    static var model: String {
        get { value("localModelName", or: defaultModel) }
        set { d.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "localModelName") }
    }

    /// Emptied, it goes back to the default.
    static var prompt: String {
        get { value("localModelPrompt", or: defaultPrompt) }
        set { d.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "localModelPrompt") }
    }

    /// On by default: the model thinks first, through its own chat template. Over ten
    /// photos that took 17–130 s each against 6–30 s without, and gave tidier text that
    /// didn't guess at what it couldn't read. Off uses `format` to skip the thinking.
    static var thinking: Bool {
        get { d.object(forKey: "localModelThinking") as? Bool ?? true }
        set { d.set(newValue, forKey: "localModelThinking") }
    }

    /// Inkling 2 thinks at length before it answers, and Ollama can't turn that off for
    /// an imported GGUF (its template ignores `think`). Written out by hand, the prompt
    /// sets the thinking effort to 0 and starts the answer.
    static let inklingFormat = "<|message_system|><|content_text|>Thinking effort level: 0<|end_message|>"
        + "<|message_user|><|content_image|>{image}<|end_message|>"
        + "<|message_user|><|content_text|>{prompt}<|end_message|><|message_model|><|content_text|>"

    /// How to ask without thinking: the full prompt in the model's own tokens, with
    /// `{image}` and `{prompt}` filled in. Empty means the model's chat template is the
    /// only way to ask it. Never set, it's Inkling's while the model is the default one.
    static var format: String {
        get {
            if let set = d.string(forKey: "localModelFormat") { return set.trimmingCharacters(in: .whitespacesAndNewlines) }
            return model == defaultModel ? inklingFormat : ""
        }
        set { d.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "localModelFormat") }
    }

    private static func value(_ key: String, or fallback: String) -> String {
        let v = d.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return v?.isEmpty == false ? v! : fallback
    }
}
