import Foundation
import os

/// A trail of what the app was doing, kept in a file so it survives a crash:
/// `Library/Logs/rlog/events.log` in the app's container. `ios/crashes.sh` pulls it
/// off the phone together with the crash reports.
///
/// Each line is written straight through to the file (no buffering in the process), so
/// the last line before a crash is on disk. Safe to call from any thread.
nonisolated enum Log {
    /// The folder `crashes.sh` copies: the event log, and what Diagnostics saves beside it.
    static let directory: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Logs/rlog", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var file: URL { directory.appending(path: "events.log") }
    private static var previous: URL { directory.appending(path: "events.1.log") }
    /// Past this the log moves to `events.1.log` and a new one starts: two files, 2 MB at most.
    private static let limit = 1_000_000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var written = 0
    private static let system = Logger(subsystem: "com.example.rlog", category: "events")

    /// `Log.event("capture", "start audio=true")` → `2026-12-02T18:04:11.482-0800 capture  start audio=true`
    static func event(_ area: String, _ message: @autoclosure () -> String) {
        let message = message()
        system.log("\(area, privacy: .public) \(message, privacy: .public)")
        // Newlines inside a message would break "one event per line".
        let flat = message.replacingOccurrences(of: "\n", with: " ⏎ ")
        let line = "\(stamp()) \(area.padding(toLength: 8, withPad: " ", startingAt: 0)) \(flat)\n"
        write(Data(line.utf8))
    }

    /// An error in full: where it was caught, its type, domain and code, and everything it
    /// carries. `localizedDescription` (what an alert shows) drops most of that.
    static func error(_ area: String, _ what: String, _ error: any Error,
                      file: String = #fileID, line: Int = #line) {
        let ns = error as NSError
        var detail = "\(what) at \(file):\(line) · \(type(of: error)) \(ns.domain) \(ns.code) · \(String(reflecting: error))"
        if let reason = ns.localizedFailureReason { detail += " · reason: \(reason)" }
        if let under = ns.userInfo[NSUnderlyingErrorKey] { detail += " · underlying: \(String(reflecting: under))" }
        event(area, detail)
    }

    /// For the uncaught-exception handler: several lines at once, as they are.
    static func raw(_ text: String) {
        write(Data((text.hasSuffix("\n") ? text : text + "\n").utf8))
    }

    private static func write(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        if handle == nil { open() }
        if written > limit { rotate() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            written += data.count
        } catch {
            // The disk is full or the file went away; try a fresh handle next time.
            self.handle = nil
        }
    }

    private static func open() {
        let path = file.path
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: file)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private static func rotate() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: file, to: previous)
        open()
    }

    private static func stamp() -> String {
        // Local time with its offset, like the crash reports: 2026-12-02T18:04:11.482-0800
        Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))
    }
}
