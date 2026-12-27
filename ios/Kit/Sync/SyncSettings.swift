import Foundation
import Security

/// Server URL lives in UserDefaults, the token in the Keychain. Both fall back to the
/// build-time defaults from Config/Local.xcconfig (via Info.plist) when unset.
nonisolated enum SyncSettings {
    private static let urlKey = "serverURL"
    private static let tokenAccount = "rlogToken"

    static var serverURL: URL? {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        let raw = UserDefaults.standard.string(forKey: urlKey) ?? infoString("RlogDefaultServerURL")
        guard let raw, !raw.isEmpty else { return nil }
        return URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingSuffix("/"))
    }

    static var serverURLString: String {
        get { serverURL?.absoluteString ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: urlKey) }
    }

    static var token: String {
        get { Keychain.read(tokenAccount) ?? infoString("RlogDefaultToken") ?? "" }
        set { Keychain.write(tokenAccount, newValue.withoutWhitespace) }
    }

    static var isConfigured: Bool { serverURL != nil && !token.isEmpty }

    /// Names this device in the hub's revisions, e.g. "iphone-3f2a9c1e" or "mac-…". Made once.
    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "deviceID") { return id }
        #if os(macOS)
        let id = "mac-" + newID().prefix(8)
        #else
        let id = "iphone-" + newID().prefix(8)
        #endif
        UserDefaults.standard.set(id, forKey: "deviceID")
        return id
    }

    // MARK: Agent (Mac mini)

    private static let agentURLKey = "agentURL"
    private static let agentTokenAccount = "agentToken"

    /// Nil means no agent: search has no ASK row.
    static var agentURL: URL? {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        let raw = UserDefaults.standard.string(forKey: agentURLKey) ?? infoString("RlogDefaultAgentURL")
        guard let raw, !raw.isEmpty else { return nil }
        return URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingSuffix("/"))
    }

    static var agentURLString: String {
        get { agentURL?.absoluteString ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: agentURLKey) }
    }

    /// PI_SERVER_TOKEN. Empty works for a server that only listens on localhost.
    static var agentToken: String {
        get { Keychain.read(agentTokenAccount) ?? infoString("RlogDefaultAgentToken") ?? "" }
        set { Keychain.write(agentTokenAccount, newValue.withoutWhitespace) }
    }

    /// Opening this once in Safari sets the inbox cookie.
    static var inboxLoginURL: URL? {
        guard let base = serverURL, !token.isEmpty else { return nil }
        var c = URLComponents(url: base.appending(path: "login"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "token", value: token)]
        return c?.url
    }

    private static func infoString(_ key: String) -> String? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: key) as? String, !s.isEmpty else { return nil }
        return s
    }
}

/// Bringing new photos in from the phone's photo library (iPhone only; see
/// PhotoLibraryImporter). Off unless turned on in Settings, per device.
nonisolated enum LibraryImportSettings {
    private static var d: UserDefaults { .standard }

    static var enabled: Bool {
        get { d.bool(forKey: "libraryImport") }
        set { d.set(newValue, forKey: "libraryImport") }
    }

    static var includeScreenshots: Bool {
        get { d.object(forKey: "libraryImportScreenshots") as? Bool ?? true }
        set { d.set(newValue, forKey: "libraryImportScreenshots") }
    }

    /// Hold the imported photos' files until the phone is on Wi-Fi.
    static var wifiOnly: Bool {
        get { d.object(forKey: "libraryImportWiFiOnly") as? Bool ?? true }
        set { d.set(newValue, forKey: "libraryImportWiFiOnly") }
    }
}

private extension String {
    nonisolated func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}

nonisolated enum Keychain {
    private static let service = "com.example.rlog"

    /// On macOS, the iOS-style keychain: no password prompts, scoped to the app.
    private static var base: [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    static func read(_ account: String) -> String? {
        var q = base
        q[kSecAttrAccount as String] = account
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ account: String, _ value: String) {
        var item = base
        item[kSecAttrAccount as String] = account
        SecItemDelete(item as CFDictionary)
        guard !value.isEmpty else { return }
        var add = item
        add[kSecValueData as String] = Data(value.utf8)
        // Readable after first unlock so background sync works while the phone is locked.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

private extension String {
    /// Tokens never contain spaces; a copy from a wrapped terminal line can add a line break.
    nonisolated var withoutWhitespace: String { filter { !$0.isWhitespace } }
}
