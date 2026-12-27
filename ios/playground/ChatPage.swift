import SwiftUI
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// The conversation with the builder is a page of the site (chat/), shown in a web view of its
/// own in the sheet, so the builder can change it. This is what that page may ask of the app:
/// `window.chat.call(name, args)`, with the verbs in `run`. Only this web view has `window.chat`,
/// and it can only open pages under /chat/, so no other page of the site can message the builder.
///
/// A page the builder wrote could learn to prompt the builder by itself. So a send goes through
/// only after a touch in this sheet, and each touch pays for one send. (The server also caps the
/// builder's turns a day.)
@Observable
final class ChatPage: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    let webView: WKWebView
    /// The page has asked for its state since it last loaded: its script runs.
    private(set) var alive = false
    /// Set when the page couldn't be loaded.
    private(set) var failed: String?

    @ObservationIgnored private var builder: Builder?
    @ObservationIgnored private var shell: Shell?
    @ObservationIgnored private var close: () -> Void = {}
    /// Closes the sheet and lets the next tap on the page pick what to talk about.
    @ObservationIgnored var point: () -> Void = {}
    @ObservationIgnored private let native = Native()
    @ObservationIgnored private var touched: Date?
    @ObservationIgnored private var loaded = false

    static let script = """
    window.chat = { call: (name, args) => window.webkit.messageHandlers.chat.postMessage({ name: name, args: args || {} }) };
    """

    override init() {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: Native.script + Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "chat")
        webView.configuration.userContentController.addScriptMessageHandler(native, contentWorld: .page, name: "native")
        native.webView = webView
        webView.navigationDelegate = self
        webView.isInspectable = true
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsLinkPreview = false
        let note = TouchNote()
        note.touched = { [weak self] in self?.touched = Date() }
        note.cancelsTouchesInView = false
        note.delaysTouchesBegan = false
        webView.addGestureRecognizer(note)
    }

    func attach(builder: Builder, shell: Shell, close: @escaping () -> Void) {
        self.builder = builder
        self.shell = shell
        self.close = close
        follow()
    }

    /// Loads the chat page if it isn't showing yet. Called when the sheet opens.
    func open() {
        if !loaded || failed != nil { reload() }
    }

    /// Shows the chat page as the site now has it.
    func reload() {
        guard let site = Config.siteURL else { failed = "No site address."; return }
        loaded = true
        alive = false
        failed = nil
        webView.load(URLRequest(url: site.appending(path: "chat/"), cachePolicy: .reloadIgnoringLocalCacheData))
    }

    // MARK: What the page is told

    private struct State: Encodable {
        let turns: [Turn]
        let revisions: [Revision]
        let working: Bool
        let activity: String
        let problem: String?
        let takes: TakeSet?
        let showing: String?
        let sees: Bool
        let showPage: Bool
        let pointing: String?
        let errors: Int
    }

    private func state() -> Data {
        guard let builder else { return Data("{}".utf8) }
        let now = State(turns: builder.turns, revisions: builder.revisions, working: builder.working, activity: builder.activity,
                        problem: builder.problem, takes: builder.takes, showing: builder.showing, sees: builder.sees,
                        showPage: builder.showPage, pointing: builder.pointing?.label, errors: shell?.errors.count ?? 0)
        return (try? JSONEncoder().encode(now)) ?? Data("{}".utf8)
    }

    /// Sends the page its state again whenever any of it changes.
    private func follow() {
        withObservationTracking { _ = state() } onChange: { [weak self] in
            Task { @MainActor in
                self?.push()
                self?.follow()
            }
        }
    }

    private func push() {
        guard alive, let json = String(data: state(), encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent(\"chat:state\", { detail: \(json) }))")
    }

    // MARK: What the page may ask

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let name = body["name"] as? String else {
            return (nil, "expected { name, args }")
        }
        do {
            return (try run(name, body["args"] as? [String: Any] ?? [:]), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func run(_ name: String, _ args: [String: Any]) throws -> Any? {
        guard let builder, let shell else { throw Native.Failure(errorDescription: "The app isn't ready yet.") }
        switch name {
        case "state":
            alive = true
            return try JSONSerialization.jsonObject(with: state())
        case "send", "sendTakes":
            let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Native.Failure(errorDescription: "Nothing to send.") }
            // One touch in the sheet, one send.
            guard let at = touched, Date().timeIntervalSince(at) < 120 else {
                throw Native.Failure(errorDescription: "A send has to follow a tap in the chat.")
            }
            touched = nil
            Task { if name == "send" { await builder.send(text) } else { await builder.sendTakes(text) } }
        case "stop":
            Task { await builder.stop() }
        case "restore":
            guard !builder.working, let revision = builder.revisions.first(where: { $0.rev == args["rev"] as? String }) else {
                throw Native.Failure(errorDescription: builder.working ? "Wait for the builder to finish." : "No such revision.")
            }
            Task { await builder.restore(revision) }
        case "look":
            builder.look(args["take"] as? String)
        case "keep":
            Task { await builder.keep() }
        case "drop":
            Task { await builder.drop() }
        case "newConversation":
            builder.startOver()
        case "setShowPage":
            builder.showPage = args["on"] as? Bool ?? true
        case "point":
            point()
        case "clearPointing":
            builder.pointing = nil
        case "home":
            shell.home()
            close()
        case "reload":
            shell.reload()
            close()
        case "close":
            close()
        default:
            throw Native.Failure(errorDescription: "No such verb: \(name)")
        }
        return nil
    }

    // MARK: Staying on the chat page

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame ?? true else { return .cancel }
        guard let url = action.request.url, let site = Config.siteURL,
              url.scheme == site.scheme, url.host() == site.host(), url.port == site.port,
              url.path().hasPrefix(site.appending(path: "chat/").path()) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode != 200 {
            failed = "The site has no chat page (\(http.statusCode))."
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        failed = "Can't reach the chat page.\n\(error.localizedDescription)"
    }
}

/// Notes that a finger came down or went up, and gets in nobody's way.
final class TouchNote: UIGestureRecognizer {
    var touched: () -> Void = {}
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { touched() }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        touched()
        state = .failed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

/// The sheet: the chat page, and a way out when the page is broken.
struct ChatSheet: View {
    let chat: ChatPage
    let builder: Builder
    /// Opens the app's own panel instead.
    let panel: () -> Void
    @State private var waited = false

    var body: some View {
        ZStack {
            Look.paper.ignoresSafeArea()
            // The page gets the whole sheet and reads the bottom safe area itself; the keyboard still lifts it.
            ChatWeb(chat: chat).ignoresSafeArea(.container)
            if chat.failed != nil || (waited && !chat.alive) {
                VStack(spacing: 18) {
                    Text(chat.failed ?? "The chat page isn't answering. It may have been broken by a change.")
                        .font(Look.font(13)).multilineTextAlignment(.center)
                    Button { chat.reload(); again() } label: { Text("TRY AGAIN").font(Look.font(12, .medium)).tracking(1) }
                    Button { Task { await builder.resetChat(); chat.reload(); again() } } label: {
                        Text("RESET THE CHAT PAGE").font(Look.font(12, .medium)).tracking(1)
                    }
                    Button(action: panel) { Text("HISTORY").font(Look.font(12, .medium)).tracking(1) }
                }
                .foregroundStyle(Look.ink).padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.paper)
            }
        }
        .task {
            chat.open()
            await builder.refresh()
        }
        .task(id: waited) {
            guard !waited else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { waited = true }
        }
    }

    private func again() { waited = false }
}

private struct ChatWeb: UIViewRepresentable {
    let chat: ChatPage
    func makeUIView(context: Context) -> WKWebView { chat.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
