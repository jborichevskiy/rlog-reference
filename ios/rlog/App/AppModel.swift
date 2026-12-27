import CoreLocation
import Foundation
import GRDB
import Observation
import Photos
import UIKit
import WidgetKit

/// App-wide state and the capture lifecycle: start → (record/stop) → attach → done.
@Observable
final class AppModel {
    static let shared = AppModel()

    let db = AppDatabase.shared
    let recorder = Recorder()
    @ObservationIgnored private(set) lazy var sync = SyncEngine(db: db) { [weak self] status in
        self?.syncStatus = status
    }

    @ObservationIgnored private(set) lazy var tracker = LocationTracker(db: db) { [weak self] in
        self?.breadcrumbKept()
    }

    /// The capture shown full-screen, if any.
    var activeCaptureID: String?
    /// What a new capture's screen reaches for as it opens (Home's TYPE, PASTE and SNAP).
    /// CaptureView takes it once.
    enum CaptureFocus { case note, camera }
    @ObservationIgnored var pendingFocus: CaptureFocus?
    /// Set by the Search quick action; the home screen opens Search and clears it.
    var wantsSearch = false
    /// Set by the Open Note shortcuts; the home screen opens the note and clears it.
    var openNote: NoteTarget?
    /// Set by tapping an "ask finished" notification; the home screen opens it and clears it.
    var openConvo: String?
    /// Set by the capture screen's ASK; the home screen opens a conversation with it and clears it.
    var pendingAsk: String?
    /// ASK was tapped and the question is being put together (the audio is being transcribed).
    private(set) var asking = false
    var syncStatus = SyncEngine.Status()
    /// Shown by Home's "Error" alert until it's dismissed. Every one is in the event log.
    var lastError: String? {
        didSet {
            if let lastError {
                Log.event("alert", "shown: \(lastError)")
            } else if oldValue != nil {
                Log.event("alert", "dismissed")
            }
        }
    }

    /// Puts an error in the alert, and all of it (type, code, where it was caught) in the
    /// event log. `what` is the plain-words lead, e.g. "Couldn't save photo".
    func show(_ error: any Error, _ what: String? = nil, file: String = #fileID, line: Int = #line) {
        Log.error("error", what ?? "error", error, file: file, line: line)
        lastError = what.map { "\($0): \(error.localizedDescription)" } ?? error.localizedDescription
    }

    @ObservationIgnored private var lastBreadcrumbSync = Date.distantPast

    private init() {
        recorder.onInterrupted = { [weak self] in
            Log.event("record", "interrupted by the system")
            self?.stopRecording()
        }
        AudioPlayback.reportError = { [weak self] in self?.lastError = $0 }
    }

    func launch() {
        try? db.finalizeAbandoned(except: nil)
        tracker.start()
        AskNotifier.shared.install()
        AskNotifier.shared.onOpen = { [weak self] in self?.openConvo = $0 }
        Task {
            await sync.startMonitoringNetwork()
            await sync.kick(force: true)
        }
        Task { await transcribePending() }
        observeShares()
        Task { await importShares() }
        libraryWatcher.start()
        Task { await importLibrary() }
        observeRecentNotes()
    }

    // MARK: Widgets

    @ObservationIgnored private var widgetsStale = false

    /// Keeps the widgets' list of recent notes (Shared/WidgetData.swift) up to date. The
    /// file is rewritten on every change; the widgets are redrawn at once when the change
    /// came in the background (a pull), and otherwise when the app is left, since typing
    /// in a note changes it on every keystroke.
    private func observeRecentNotes() {
        Task {
            let observation = ValueObservation.tracking { db in
                try Capture.filter(Column("kind") == "note" && Capture.Columns.deletion == nil)
                    .order(Capture.Columns.updatedAt.desc, Column("id")).limit(RecentNotes.limit).fetchAll(db)
                    .map { RecentNotes.Item(id: $0.id, name: $0.noteName, day: $0.dailyDate, updatedAt: $0.updatedAt) }
            }
            do {
                for try await notes in observation.removeDuplicates().values(in: db.writer) {
                    guard notes != RecentNotes.read() else { continue }
                    RecentNotes.write(notes)
                    widgetsStale = true
                    if UIApplication.shared.applicationState != .active { reloadWidgets() }
                }
            } catch {
                Log.error("widgets", "watching recent notes", error)
            }
        }
    }

    /// Called when the app stops being in front.
    func reloadWidgets() {
        guard widgetsStale else { return }
        widgetsStale = false
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// An rlog:// link, from a widget.
    func open(_ url: URL) {
        Log.event("app", "open \(url.host ?? "-")\(url.path)")
        switch WidgetLink.destination(url) {
        case .note(let id, let day): openNote = NoteTarget(id: id, day: day)
        case .capture(.voice): Task { await startCapture(withAudio: true) }
        case .capture(.photo): Task { await startCapture(withAudio: false, focus: .camera) }
        case .capture(.text): Task { await startCapture(withAudio: false, focus: .note) }
        case .capture(.paste): startCaptureFromClipboard()
        case nil: break
        }
    }

    /// A typed capture that starts with what is on the clipboard. Call it from the tap,
    /// so iOS's paste prompt has a reason to show.
    func startCaptureFromClipboard() {
        let pasteboard = UIPasteboard.general
        let pasted = pasteboard.hasStrings || pasteboard.hasURLs
            ? pasteboard.string ?? pasteboard.url?.absoluteString : nil
        Task { await startCapture(withAudio: false, focus: .note, text: pasted) }
    }

    // MARK: Photo library

    @ObservationIgnored private var importingLibrary = false
    @ObservationIgnored private var importLibraryAgain = false
    @ObservationIgnored private lazy var libraryWatcher = PhotoLibraryWatcher {
        Task { @MainActor in await AppModel.shared.importLibrary() }
    }

    /// Brings in photos that arrived in the photo library since last time (Settings →
    /// PHOTO LIBRARY). Runs at launch, on foreground, when the library changes while
    /// we're running, and on background wakes.
    func importLibrary() async {
        guard LibraryImportSettings.enabled else { return }
        if importingLibrary { importLibraryAgain = true; return }
        importingLibrary = true
        // A wake in the background is short; ask for time to finish the photo in hand.
        let background = UIApplication.shared.beginBackgroundTask(withName: "library import")
        defer {
            importingLibrary = false
            UIApplication.shared.endBackgroundTask(background)
        }
        repeat {
            importLibraryAgain = false
            let outcome = await PhotoLibraryImporter.run(into: db)
            // A photo with no location of its own (a screenshot) takes where the phone was.
            for capture in outcome.unplaced {
                if let crumb = tracker.fix(near: capture.at) { setLocation(of: capture.id, to: crumb) }
            }
            if outcome.imported > 0 { await sync.kick(force: true) }
            if outcome.more { importLibraryAgain = true }
        } while importLibraryAgain
    }

    /// Turns the import on or off. Turning it on asks for full library access and starts
    /// from now; photos already in the library are left alone. Returns whether it's on.
    @discardableResult
    func setLibraryImport(_ on: Bool) async -> Bool {
        guard on else {
            LibraryImportSettings.enabled = false
            return false
        }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard PhotoLibraryImporter.access == .full else { return false }
        PhotoLibraryImporter.start()
        LibraryImportSettings.enabled = true
        libraryWatcher.start()
        return true
    }

    /// Removes one photo from a capture, everywhere.
    func deletePhoto(_ attachmentID: String) {
        do {
            try db.deleteAttachment(attachmentID)
        } catch {
            show(error, "Couldn't delete photo")
            return
        }
        Task { await sync.kick(force: true) }
    }

    // MARK: Share extension

    @ObservationIgnored private var importing = false
    @ObservationIgnored private var importAgain = false

    /// Imports whatever the share extension left in the inbox. Runs at launch, on
    /// foreground, when the extension saves while we're running, and on background wakes.
    func importShares() async {
        if importing { importAgain = true; return }
        importing = true
        defer { importing = false }
        repeat {
            importAgain = false
            let captures = await ShareImporter.importPending(into: db)
            guard !captures.isEmpty else { continue }
            for c in captures {
                if Date().timeIntervalSince(c.createdAt) < 120 {
                    // Shared just now: a fresh fix is as good as a capture's.
                    Task { await attachLocation(to: c.id) }
                } else if let crumb = tracker.fix(near: c.createdAt) {
                    setLocation(of: c.id, to: crumb)
                }
            }
            await sync.kick(force: true)
            await transcribePending()
        } while importAgain
    }

    private func observeShares() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in Task { @MainActor in await AppModel.shared.importShares() } },
            ShareInbox.didSave as CFString, nil, .deliverImmediately)
    }

    // MARK: Transcription (derived data; failures are fine)

    @ObservationIgnored private var transcribing = false
    @ObservationIgnored private var transcribeAgain = false
    /// Tried this session; don't hammer a file that keeps failing. Retried next launch.
    @ObservationIgnored private var transcribeAttempted: Set<String> = []

    /// Transcribes finished audio captures that don't have a transcript yet, one at a time.
    func transcribePending() async {
        if transcribing { transcribeAgain = true; return }
        transcribing = true
        defer { transcribing = false }
        repeat {
            transcribeAgain = false
            let todo: [(captureID: String, path: String)] = (try? await db.writer.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT c.id, a.local_path FROM captures c
                    JOIN attachments a ON a.capture_id = c.id AND a.kind = 'audio'
                    WHERE c.transcript IS NULL AND c.status != 'recording' AND a.duration_s IS NOT NULL
                    ORDER BY c.created_at DESC
                    """).map { (captureID: $0["id"], path: $0["local_path"]) }
            }) ?? []
            for item in todo where !transcribeAttempted.contains(item.captureID) {
                transcribeAttempted.insert(item.captureID)
                Log.event("transcr", "file \(item.captureID.prefix(8)) begin (\(MediaStore.size(of: item.path) ?? 0) bytes)")
                do {
                    let text = try await Transcriber.transcribe(fileAt: MediaStore.url(for: item.path))
                    Log.event("transcr", "file \(item.captureID.prefix(8)) done, \(text.count) chars")
                    // The audio may have been deleted (Capture → DELETE) while this ran.
                    let stillThere = try await db.writer.read { db in
                        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM attachments WHERE local_path = ?)",
                                          arguments: [item.path])
                    } ?? false
                    guard stillThere else { continue }
                    try db.updateCapture(item.captureID) { $0.transcript = text }
                    await sync.kick()
                } catch {
                    Log.event("transcr", "file \(item.captureID.prefix(8)) failed: \(error)")
                }
            }
        } while transcribeAgain
    }

    /// While tracking in the background the app is awake anyway; push breadcrumbs every ~10 min.
    private func breadcrumbKept() {
        guard Date().timeIntervalSince(lastBreadcrumbSync) > 600 else { return }
        lastBreadcrumbSync = Date()
        Task { await sync.kick() }
        Task { await importShares() }
        Task { await importLibrary() }
    }

    // MARK: Tracks

    /// Starts a track: enhanced location, about a point a second, until `stopTrack`.
    /// The track is a capture from the start, so it's in History and syncs while it records.
    func startTrack() {
        guard tracker.activeTrackID == nil else { return }
        let now = Date()
        var capture = Capture(id: newID(), createdAt: now, updatedAt: now, status: .done)
        capture.kind = Track.kind
        if let here = tracker.lastKept, now.timeIntervalSince(here.timestamp) < 120 {
            capture.lat = here.coordinate.latitude
            capture.lon = here.coordinate.longitude
            capture.hAccuracy = here.horizontalAccuracy
        }
        do {
            try db.writer.write { try capture.insert($0) }
        } catch {
            show(error, "Couldn't start track")
            return
        }
        tracker.beginTrack(id: capture.id, at: now)
        Task { await sync.kick(force: true) }
    }

    /// Ends the track and goes back to ordinary breadcrumbs. One that never got going
    /// (under a minute, under 20 m, nothing written on it) is thrown away: a stray tap.
    func stopTrack() {
        guard let id = tracker.activeTrackID, let started = tracker.trackStartedAt else { return }
        let now = Date()
        let meters = tracker.endTrack()
        let first = try? db.writer.read { try Track.points($0, id: id).first }
        let note = (try? db.writer.read { try Capture.fetchOne($0, key: id) })?.text ?? ""
        if now.timeIntervalSince(started) < 60 && meters < 20 && note.isEmpty {
            delete(id)
            return
        }
        try? db.updateCapture(id) { c in
            c.endedAt = now
            c.distanceM = meters
            // Where it started, if there was no fix yet when it began.
            if c.lat == nil, let first {
                c.lat = first.lat; c.lon = first.lon; c.hAccuracy = first.hAccuracy; c.altitude = first.altitude
            }
        }
        Task { await sync.kick(force: true) }
    }

    // MARK: Capture lifecycle

    /// Creates the capture row first (so nothing is lost), then starts audio and location.
    /// On a call the mic is taken, so the capture opens without audio (text/photos still work).
    /// `focus` and `text` are for captures that start with typing, pasted text or the camera
    /// rather than the mic; they only apply to a new capture.
    func startCapture(withAudio requested: Bool, focus: CaptureFocus? = nil, text: String? = nil) async {
        let withAudio = requested && !recorder.onCall
        Log.event("capture", "start audio=\(withAudio) focus=\(focus.map { "\($0)" } ?? "-") text=\(text?.count ?? 0) open=\(activeCaptureID?.prefix(8) ?? "-")")
        if let current = activeCaptureID {
            // Already capturing: the button press just brings it back to the front.
            if withAudio, !recorder.isRecording, (try? hasAudio(current)) == false {
                await startRecording(into: current)
            }
            return
        }

        let now = Date()
        let capture = Capture(id: newID(), createdAt: now, updatedAt: now,
                              text: text.flatMap { $0.isEmpty ? nil : $0 },
                              status: withAudio ? .recording : .open)
        do {
            try await db.writer.write { try capture.insert($0) }
        } catch {
            show(error, "Couldn't create capture")
            return
        }
        pendingFocus = focus
        activeCaptureID = capture.id
        Log.event("capture", "\(capture.id.prefix(8)) created")

        if withAudio { await startRecording(into: capture.id) }

        Task { await attachLocation(to: capture.id) }
    }

    private func hasAudio(_ captureID: String) throws -> Bool {
        try db.writer.read { db in
            try Attachment.filter(Attachment.Columns.captureId == captureID)
                .filter(Attachment.Columns.kind == Attachment.Kind.audio.rawValue).fetchCount(db) > 0
        }
    }

    private func startRecording(into captureID: String) async {
        let attID = newID()
        let audio = Attachment(
            id: attID, captureId: captureID, kind: .audio, mime: "audio/mp4", bytes: nil, durationS: nil,
            localPath: MediaStore.relativePath(captureId: captureID, attachmentId: attID, ext: "m4a"),
            uploaded: false, createdAt: Date())
        do {
            let url = try MediaStore.prepare(audio.localPath)
            // Row before recorder: if we crash mid-note the file is still tracked and synced.
            try await db.writer.write { db in
                try audio.insert(db)
                try db.execute(sql: "UPDATE captures SET status = 'recording' WHERE id = ?", arguments: [captureID])
            }
            try await recorder.start(to: url)
        } catch {
            Log.event("record", "start failed: \(error)")
            show(error)
            try? await db.writer.write { db in
                _ = try audio.delete(db)
                try db.execute(sql: "UPDATE captures SET status = 'open' WHERE id = ?", arguments: [captureID])
            }
        }
    }

    func stopRecording(transcribe: Bool = true) {
        guard let id = activeCaptureID, recorder.isRecording else { return }
        let duration = recorder.stop()
        Log.event("capture", "\(id.prefix(8)) stop recording, \(String(format: "%.1f", duration))s transcribe=\(transcribe)")
        do {
            try db.writer.write { db in
                if var audio = try Attachment.filter(Attachment.Columns.captureId == id)
                    .filter(Attachment.Columns.kind == Attachment.Kind.audio.rawValue).fetchOne(db) {
                    audio.durationS = duration
                    audio.bytes = MediaStore.size(of: audio.localPath)
                    try audio.update(db)
                }
            }
            try db.updateCapture(id) { $0.status = .open }
        } catch {
            show(error)
        }
        if transcribe { Task { await transcribePending() } }
    }

    /// The capture screen's ASK: what was said, then the note, goes to the agent as a
    /// question. The capture was a question rather than something to remember, so it's
    /// thrown away; one with photos is kept, since those can't go along.
    func askFromCapture() async {
        guard let id = activeCaptureID, !asking else { return }
        Log.event("capture", "\(id.prefix(8)) ask")
        asking = true
        defer { asking = false }
        if recorder.isRecording { stopRecording(transcribe: false) }

        let found = try? await db.writer.read { db in
            (try Capture.fetchOne(db, key: id),
             try Attachment.filter(Attachment.Columns.captureId == id).fetchAll(db))
        }
        guard let found, let capture = found.0 else { return }
        let attachments = found.1
        var spoken = capture.transcript ?? ""
        if let audio = attachments.first(where: { $0.kind == .audio }) {
            // The file's transcript is better than the live preview; a question is short, so it's quick.
            if spoken.isEmpty {
                spoken = (try? await Transcriber.transcribe(fileAt: MediaStore.url(for: audio.localPath))) ?? ""
            }
            if spoken.isEmpty { spoken = recorder.live.text }
        }
        // Cancelled or finished while transcribing.
        guard activeCaptureID == id else { return }
        // The note as it is now; it may have been typed into while transcribing.
        let note = (try? await db.writer.read { try Capture.fetchOne($0, key: id) })?.text ?? ""
        let question = [spoken, note]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !question.isEmpty else {
            lastError = "Nothing to ask: no speech was found."
            return
        }
        if attachments.contains(where: { $0.kind == .photo }) { finishCapture() } else { cancelCapture() }
        pendingAsk = question
    }

    /// Drops the open capture's audio (after STOP, or mid-recording) for a text-only note.
    /// No confirmation: it's for the "I just wanted to type" case.
    func discardAudio() {
        guard let id = activeCaptureID else { return }
        Log.event("capture", "\(id.prefix(8)) discard audio")
        if recorder.isRecording { recorder.stop() }
        do {
            let paths = try db.writer.write { db -> [String] in
                let audio = try Attachment.filter(Attachment.Columns.captureId == id)
                    .filter(Attachment.Columns.kind == Attachment.Kind.audio.rawValue).fetchAll(db)
                _ = try Attachment.deleteAll(db, keys: audio.map(\.id))
                return audio.map(\.localPath)
            }
            for path in paths { try? FileManager.default.removeItem(at: MediaStore.url(for: path)) }
            try db.updateCapture(id) { c in
                c.status = .open
                c.transcript = nil
            }
        } catch {
            show(error, "Couldn't delete audio")
        }
        // A new recording into this capture (Action Button again) should still get transcribed.
        transcribeAttempted.remove(id)
    }

    /// Adds a photo to the open capture, or to `captureID` (an older one, from its detail
    /// screen). Camera shots also go to the camera roll when that's on in Settings.
    func addPhoto(_ image: UIImage, to captureID: String? = nil, fromCamera: Bool = false) {
        guard let id = captureID ?? activeCaptureID else { return }
        Log.event("capture", "\(id.prefix(8)) add photo \(Int(image.size.width * image.scale))×\(Int(image.size.height * image.scale)) camera=\(fromCamera)")
        if fromCamera && SaveToPhotos.enabled { SaveToPhotos.save(image) }
        let attID = newID()
        let path = MediaStore.relativePath(captureId: id, attachmentId: attID, ext: "jpg")
        Task.detached(priority: .userInitiated) {
            guard let data = PhotoProcessing.jpeg(from: image) else { return }
            do {
                try data.write(to: try MediaStore.prepare(path), options: .atomic)
                let att = Attachment(id: attID, captureId: id, kind: .photo, mime: "image/jpeg",
                                     bytes: data.count, durationS: nil, localPath: path,
                                     uploaded: false, createdAt: Date())
                try await AppDatabase.shared.writer.write { try att.insert($0) }
                try AppDatabase.shared.updateCapture(id) { _ in }
            } catch {
                await MainActor.run { AppModel.shared.show(error, "Couldn't save photo") }
            }
        }
    }

    func setText(_ text: String) {
        guard let id = activeCaptureID else { return }
        let value = text.isEmpty ? nil : text
        try? db.updateCapture(id) { $0.text = value }
    }

    /// Marks the capture done and queues it. Called by Done and by leaving the screen.
    func finishCapture() {
        guard let id = activeCaptureID else { return }
        Log.event("capture", "\(id.prefix(8)) finish recording=\(recorder.isRecording)")
        if recorder.isRecording { stopRecording() }
        do {
            try db.updateCapture(id) { $0.status = .done }
        } catch {
            Log.event("capture", "\(id.prefix(8)) couldn't mark done: \(error)")
        }
        activeCaptureID = nil
        Log.event("capture", "\(id.prefix(8)) finished")
        Task { await sync.kick(force: true) }
    }

    // MARK: Deleting

    /// Deletes from the phone and the server. The server delete is queued in the row
    /// (works offline) and sent by SyncEngine; the row never uploads again.
    func delete(_ captureID: String) {
        guard captureID != activeCaptureID else { return }
        // Deleting the track being recorded ends it.
        if captureID == tracker.activeTrackID { tracker.endTrack() }
        do {
            try db.delete(captureID)
        } catch {
            show(error, "Couldn't delete")
            return
        }
        Task { await sync.kick(force: true) }
    }

    /// Hides a capture from History without deleting it. Syncs like any other edit.
    func setArchived(_ captureID: String, _ archived: Bool) {
        do {
            try db.setArchived(captureID, archived)
        } catch {
            show(error, "Couldn't \(archived ? "archive" : "unarchive")")
            return
        }
        Task { await sync.kick(force: true) }
    }

    /// Throws the open capture away. It was never `done`, so it never reached the server.
    func cancelCapture() {
        guard let id = activeCaptureID else { return }
        Log.event("capture", "\(id.prefix(8)) cancel")
        if recorder.isRecording { recorder.stop() }
        activeCaptureID = nil
        do {
            _ = try db.writer.write { try Capture.deleteOne($0, key: id) }
        } catch {
            show(error, "Couldn't discard")
        }
        try? FileManager.default.removeItem(at: MediaStore.root.appending(path: id))
    }

    private func attachLocation(to captureID: String) async {
        // A track already has a fix from the last second or two: no need to wait for one.
        let tracked = tracker.activeTrackID == nil ? nil
            : tracker.lastKept.flatMap { Date().timeIntervalSince($0.timestamp) < 5 ? $0 : nil }
        let fresh: CLLocation?
        if let tracked { fresh = tracked } else { fresh = await LocationService.bestFix() }
        if let loc = fresh {
            try? db.updateCapture(captureID) { c in
                c.lat = loc.coordinate.latitude
                c.lon = loc.coordinate.longitude
                c.hAccuracy = loc.horizontalAccuracy
                c.altitude = loc.verticalAccuracy >= 0 ? loc.altitude : nil
            }
        } else if let crumb = tracker.recentFix() {
            // No fresh fix in time (indoors, airplane mode): fall back to the latest breadcrumb.
            setLocation(of: captureID, to: crumb)
        } else {
            return
        }
        // If the capture already finished, make sure the location gets out too.
        await sync.kick()
    }

    private func setLocation(of captureID: String, to crumb: LocationPoint) {
        try? db.updateCapture(captureID) { c in
            c.lat = crumb.lat
            c.lon = crumb.lon
            c.hAccuracy = crumb.hAccuracy
            c.altitude = crumb.altitude
        }
    }
}
