import Foundation

/// Where the playground lives. Built-in values come from Config/Local.xcconfig through Info.plist;
/// a launch argument of the same name wins (`-PlaySiteURL http://127.0.0.1:8789`), for the simulator.
nonisolated enum Config {
    private static func value(_ key: String) -> String {
        let given = UserDefaults.standard.string(forKey: key) ?? Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
        return given.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private static func url(_ key: String) -> URL? {
        let s = value(key)
        return s.isEmpty ? nil : URL(string: s)
    }

    /// The site the builder edits, served by agent/src/play.ts.
    static var siteURL: URL? { url("PlaySiteURL") }
    static var siteToken: String { value("PlaySiteToken") }
    /// The agent's API, for the conversation and the site's history.
    static var agentURL: URL? { url("PlayAgentURL") }
    static var agentToken: String { value("PlayAgentToken") }
    static var skipPermissions: Bool { UserDefaults.standard.bool(forKey: "PlaySkipPermissions") }
}
