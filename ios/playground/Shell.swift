import CoreLocation
import SwiftUI
import WebKit

/// The web view that shows the site, and what the app does on the page's behalf:
/// - keeps it on its own site (any other link is refused),
/// - says yes when the page asks for the camera, the microphone, motion or location, so the page
///   never shows a prompt of its own. (The app itself asks once, at first launch.)
@Observable
final class Shell: NSObject, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    /// Set when the page can't be shown, in words for the screen.
    var problem: String?
    /// Three fingers on the page, or a shake: open the conversation.
    var summon: () -> Void = {}
    /// Errors the page has thrown since the site last changed, newest last. Sent to the builder
    /// with the next message, so it can see what broke.
    private(set) var errors: [String] = []
    @ObservationIgnored private let native = Native()
    /// A page asks to send words to the builder (text, as a new conversation or not). Throws when
    /// it may not, e.g. while three takes are open.
    @ObservationIgnored var ask: (String, Bool) throws -> Void = { _, _ in }
    /// The last time a finger touched the page that hasn't paid for a send yet.
    @ObservationIgnored private var touched: Date?

    /// Only to ask for the app's own location permission; the page uses `navigator.geolocation`.
    @ObservationIgnored private let location = CLLocationManager()

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // Pages are apps, not documents: a held finger is a gesture of the page's, so it mustn't
        // start a text selection or a link preview. Fields you type in keep theirs.
        config.userContentController.addUserScript(WKUserScript(source: """
            const s = document.createElement("style");
            s.textContent = "*:not(input):not(textarea){-webkit-user-select:none;-webkit-touch-callout:none}";
            document.documentElement.appendChild(s);
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.addUserScript(WKUserScript(source: Native.script + Self.errorWatch, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.configuration.userContentController.addScriptMessageHandler(native, contentWorld: .page, name: "native")
        webView.configuration.userContentController.add(self, name: "pageError")
        native.webView = webView
        // A page may message the builder, but only as the result of a touch: one touch, one
        // message. So a page can offer "hold, speak, let go to send", and can't prompt by itself.
        native.send = { [weak self] text, fresh in
            guard let self, let at = touched, Date().timeIntervalSince(at) < 20 else {
                throw Native.Failure(errorDescription: "builder.send has to follow a touch on the page.")
            }
            touched = nil
            try ask(text, fresh)
        }
        native.openChat = { [weak self] in self?.summon() }
        let note = TouchNote()
        note.touched = { [weak self] in self?.touched = Date() }
        note.cancelsTouchesInView = false
        note.delaysTouchesBegan = false
        note.delegate = self
        webView.addGestureRecognizer(note)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isInspectable = true
        webView.isOpaque = false
        webView.backgroundColor = .clear
        // The page gets the whole screen and reads the safe areas itself.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(threeFingers))
        tap.numberOfTouchesRequired = 3
        tap.delegate = self
        webView.addGestureRecognizer(tap)
        webView.allowsLinkPreview = false
    }

    /// Signs the web view in and opens the home screen.
    func start() async {
        guard let site = Config.siteURL, let host = site.host() else {
            problem = "No site address. Set PLAY_URL in agent/.env, run ios/scripts/gen-local-config.sh and rebuild."
            return
        }
        // The token goes in as a cookie the page's own code can't read.
        var cookie: [HTTPCookiePropertyKey: Any] = [
            .name: "play", .value: Config.siteToken, .domain: host, .path: "/",
            .expires: Date(timeIntervalSinceNow: 400 * 86_400), HTTPCookiePropertyKey("HttpOnly"): "TRUE",
        ]
        if site.scheme == "https" { cookie[.secure] = "TRUE" }
        if let cookie = HTTPCookie(properties: cookie) {
            await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        }
        location.requestWhenInUseAuthorization()
        home()
    }

    func home() {
        guard let site = Config.siteURL else { return }
        problem = nil
        webView.load(URLRequest(url: site, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    /// Shows the page again as the site now is. Before anything has loaded, opens the home screen.
    func reload() {
        errors = []
        if webView.url == nil { home() } else { problem = nil; webView.reloadFromOrigin() }
    }

    /// Tells the app about anything that goes wrong in the page: a thrown error, a rejected
    /// promise, a file that didn't load, something the browser's policy blocked.
    private static let errorWatch = """
    (() => {
      const tell = (text) => window.webkit.messageHandlers.pageError.postMessage(location.pathname + ": " + String(text).slice(0, 300));
      const short = (u) => String(u || "").replace(location.origin, "");
      addEventListener("error", (e) => {
        if (e.target && e.target !== window) return tell("couldn't load " + short(e.target.src || e.target.href));
        tell((e.message || "error") + (e.filename ? " (" + short(e.filename) + ":" + e.lineno + ")" : ""));
      }, true);
      addEventListener("unhandledrejection", (e) => tell("unhandled rejection: " + (e.reason && e.reason.message || e.reason)));
      addEventListener("securitypolicyviolation", (e) => tell("blocked by the page's policy (" + e.violatedDirective + "): " + (short(e.blockedURI) || "inline code")));
    })();
    """

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, !errors.contains(text) else { return }
        errors = Array((errors + [text]).suffix(8))
    }

    /// A picture of the page as it looks now, as a base64 JPEG about 600 pixels wide.
    func snapshot() async -> String? {
        guard webView.url != nil, let image = try? await webView.takeSnapshot(configuration: nil), image.size.width > 0 else { return nil }
        let width = 600.0
        let size = CGSize(width: width, height: (image.size.height * width / image.size.width).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return small.jpegData(compressionQuality: 0.6)?.base64EncodedString()
    }

    @objc private func threeFingers() { summon() }

    /// What is on the page at a point: enough for the builder to find it in the site's files.
    func element(at point: CGPoint) async -> Pointing? {
        let js = """
        const e = document.elementFromPoint(x, y);
        if (!e) return null;
        const r = e.getBoundingClientRect(), path = [];
        for (let n = e; n && n.nodeType === 1 && path.length < 5; n = n.parentElement) {
          path.unshift(n.tagName.toLowerCase() + (n.id ? "#" + n.id : "") + [...n.classList].map((c) => "." + c).join(""));
        }
        return JSON.stringify({ page: location.pathname, path: path.join(" > "), tag: e.tagName.toLowerCase(),
          text: (e.innerText || e.getAttribute("alt") || "").trim().slice(0, 200),
          x: r.x, y: r.y, w: r.width, h: r.height, vw: innerWidth, vh: innerHeight });
        """
        struct Found: Decodable { let page, path, tag, text: String; let x, y, w, h, vw, vh: Double }
        guard let json = try? await webView.callAsyncJavaScript(js, arguments: ["x": point.x, "y": point.y], contentWorld: .page) as? String,
              let found = try? JSONDecoder().decode(Found.self, from: Data(json.utf8)) else { return nil }
        let shown = found.text.isEmpty ? "" : " Its text: \"\(found.text)\"."
        let note = "[Pointing at an element on the page \(found.page): \(found.path). It sits at \(Int(found.x)),\(Int(found.y)), "
            + "\(Int(found.w))×\(Int(found.h)), on a \(Int(found.vw))×\(Int(found.vh)) screen.\(shown)]"
        let label = found.text.isEmpty ? "<\(found.tag)>" : String(found.text.prefix(40))
        return Pointing(note: note, label: label, rect: CGRect(x: found.x, y: found.y, width: found.w, height: found.h))
    }

    /// Shows one of the three takes (a, b, c), or the site itself for nil. The server reads the cookie.
    func setTake(_ name: String?) async {
        guard let site = Config.siteURL, let host = site.host() else { return }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        if let name, let cookie = HTTPCookie(properties: [.name: "take", .value: name, .domain: host, .path: "/"]) {
            await store.setCookie(cookie)
        } else {
            for cookie in await store.allCookies() where cookie.name == "take" { await store.deleteCookie(cookie) }
        }
        reload()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // MARK: Staying on the site

    private func isSite(_ url: URL?) -> Bool {
        guard let url, let site = Config.siteURL else { return false }
        return url.scheme == site.scheme && url.host() == site.host() && url.port == site.port
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        isSite(action.request.url) ? .allow : .cancel
    }

    /// `window.open` and links that ask for a new window open nothing.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode == 401 {
            problem = "The site refused the token (401). Check PLAY_TOKEN and rebuild."
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        problem = "Can't reach the playground.\n\(error.localizedDescription)"
    }

    // MARK: Permissions the page asks for

    private func decision(_ origin: WKSecurityOrigin) -> WKPermissionDecision {
        origin.host == Config.siteURL?.host() ? .grant : .deny
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        decision(origin)
    }

    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo) async -> WKPermissionDecision {
        decision(origin)
    }

    /// New in iOS 27: before it, a web view asked for location itself, once per page.
    @available(iOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision {
        decision(origin)
    }
}

struct WebView: UIViewRepresentable {
    let shell: Shell
    func makeUIView(context: Context) -> WKWebView { shell.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

extension Notification.Name {
    static let shaken = Notification.Name("playground.shaken")
}

extension UIWindow {
    /// A shake reaches the window whatever the page is doing, so it always opens the conversation.
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake { NotificationCenter.default.post(name: .shaken, object: nil) }
        super.motionEnded(motion, with: event)
    }
}
