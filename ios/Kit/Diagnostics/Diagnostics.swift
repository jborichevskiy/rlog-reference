import Foundation
#if os(iOS)
import MetricKit
import UIKit
#endif

/// What's kept about a crash, on top of the report iOS writes itself:
/// - the event log (`Log`) says what the app was doing up to the last line;
/// - an uncaught Objective-C exception (AVFoundation and Speech raise these) gets its
///   name, reason and stack written to the event log before the app dies;
/// - MetricKit hands over a crash diagnostic at the next launch, saved as JSON in
///   `Library/Logs/rlog/metrickit/`.
/// A Swift trap (a failed unwrap, an index out of range, an actor check) can't be caught
/// in the process; for those there's the system crash report and the MetricKit one.
/// `ios/crashes.sh` pulls all of it off the phone.
nonisolated enum Diagnostics {
    /// Call first thing at launch.
    static func install() {
        let info = Bundle.main.infoDictionary ?? [:]
        let built = (Bundle.main.executableURL
            .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] } as? Date)
            .map { $0.formatted(.iso8601) } ?? "?"
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        Log.event("launch", "──────── \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?")) built \(built) · \(system)")

        // The last run never reached the background: it crashed, or was killed, in front of you.
        if UserDefaults.standard.bool(forKey: inFrontKey) {
            Log.event("launch", "the previous run ended while in the foreground")
        }
        UserDefaults.standard.set(false, forKey: inFrontKey)

        NSSetUncaughtExceptionHandler { exception in
            Log.raw("""
                \(Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))) CRASH    uncaught exception \(exception.name.rawValue): \(exception.reason ?? "")
                \(exception.callStackSymbols.joined(separator: "\n"))
                """)
        }

        crashIfAsked()

        #if os(iOS)
        MetricKitSubscriber.shared.start()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in Log.event("app", "memory warning") }
        #endif
    }

    /// Debug builds: `-rlogCrash exception` or `-rlogCrash trap` as a launch argument crashes
    /// two seconds in, to check that a crash still ends up where `crashes.sh` finds it.
    static func crashIfAsked() {
        #if DEBUG
        guard let kind = UserDefaults.standard.string(forKey: "rlogCrash") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            Log.event("app", "crashing on purpose: \(kind)")
            if kind == "exception" {
                NSException(name: .internalInconsistencyException, reason: "rlogCrash test", userInfo: nil).raise()
            } else {
                fatalError("rlogCrash test")
            }
        }
        #endif
    }

    /// Whether the app is in front, remembered across launches (see `install`).
    static func inFront(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: inFrontKey)
    }

    private static let inFrontKey = "diagnostics.inFront"
}

#if os(iOS)
/// Saves each diagnostic payload (crashes, hangs) as MetricKit's own JSON.
private nonisolated final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = MetricKitSubscriber()

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let dir = Log.directory.appending(path: "metrickit", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for payload in payloads {
            let crashes = payload.crashDiagnostics?.count ?? 0
            let hangs = payload.hangDiagnostics?.count ?? 0
            let stamp = payload.timeStampEnd.formatted(.iso8601.timeSeparator(.omitted))
            let name = "\(stamp)-\(crashes)crash-\(hangs)hang.json"
            try? payload.jsonRepresentation().write(to: dir.appending(path: name), options: .atomic)
            Log.event("metrickit", "diagnostics: \(crashes) crash, \(hangs) hang → \(name)")
            for crash in payload.crashDiagnostics ?? [] {
                let reason = crash.terminationReason ?? ""
                let exception = crash.exceptionReason.map { " · \($0.composedMessage)" } ?? ""
                Log.event("metrickit", "crash: signal \(crash.signal ?? 0) type \(crash.exceptionType ?? 0) \(reason)\(exception)")
            }
        }
        // Keep the newest 30.
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        for old in files.dropLast(30) { try? FileManager.default.removeItem(at: dir.appending(path: old)) }
    }
}
#endif
