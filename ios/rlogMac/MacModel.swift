import Foundation
import Observation

/// App-wide state on the Mac: the local database, sync, and the few actions that change
/// captures. Everything else reads the database directly.
@Observable
final class MacModel {
    static let shared = MacModel()

    let db = AppDatabase.shared
    @ObservationIgnored private(set) lazy var sync = SyncEngine(db: db) { [weak self] status in
        self?.syncStatus = status
    }

    /// Captions photos with the local model, when started from the sidebar.
    @ObservationIgnored private(set) lazy var library = LibraryDescriber(db: db) { [weak self] in self?.nudge() }

    var syncStatus = SyncEngine.Status()
    /// Photos being captioned on request right now.
    var describing: Set<String> = []
    var lastError: String?
    /// The single main window exposes this to the View menu while editing a note.
    var noteFocus: Bool?
    func toggleNoteFocus() { noteFocus?.toggle() }

    /// New Note (⌘N).
    var composing = false
    /// Bumped when a conversation changes, so the list reloads.
    var askRevision = 0
    /// Set by clicking an "ask finished" notification; the main window shows it and clears it.
    var openConvo: String?
    /// Set by a chip in the menu-bar panel's answer; the main window shows that capture and clears it.
    var openSource: Capture?
    /// Set by View → Map; the main window switches to the map and clears it.
    var openMap = false
    var openToday = false
    /// Set by View → Search Everything (⌘K); the main window shows the search panel and clears it.
    var openSearch = false
    /// Set by View → Hide Sidebar (⌃⌘S); the main window opens or closes its sidebar and clears it.
    var toggleSidebar = false
    /// Kept by the main window, for the menu item's name.
    var sidebarShown = true
    /// Set by View → Back (-1) and Forward (1); the main window goes there and clears it.
    var travel = 0
    /// Set by File → Import Obsidian Folder…; the main window shows the import sheet and clears it.
    var openImport = false
    /// Set by File → Open Note in New Window; the main window moves its note out and clears it.
    var popOutNote = false

    @ObservationIgnored private var launched = false
    @ObservationIgnored private var ticker: Task<Void, Never>?

    private init() {
        AudioPlayback.reportError = { [weak self] in self?.lastError = $0 }
    }

    /// Starts syncing: now, when the network comes back, and every minute.
    func launch() {
        guard !launched else { return }
        launched = true
        library.observe()
        Task {
            await sync.startMonitoringNetwork()
            await sync.kick(force: true)
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.sync.kick()
            }
        }
    }

    func kick() {
        Task { await sync.kick(force: true) }
    }

    /// A sync pass if none is due to wait: unlike `kick`, it respects the backoff after failures.
    private func nudge() {
        Task { await sync.kick() }
    }

    func addNote(_ text: String, photos: [Data]) -> Bool {
        let capture: Capture
        do {
            guard let saved = try db.addNote(text, photos: photos) else { return false }
            capture = saved
        } catch {
            lastError = "Couldn't save: \(error.localizedDescription)"
            return false
        }
        kick()
        Task { await tagLocation(capture.id) }
        return true
    }

    /// Adds where this Mac is to a note just saved. A Mac finds itself from nearby Wi-Fi,
    /// to within tens of metres at best, so it settles for less than the phone does.
    private func tagLocation(_ id: String) async {
        guard let loc = await LocationService.bestFix(within: .seconds(8), goodEnough: 100) else { return }
        do {
            try db.updateCapture(id) { c in
                c.lat = loc.coordinate.latitude
                c.lon = loc.coordinate.longitude
                c.hAccuracy = loc.horizontalAccuracy
                c.altitude = loc.verticalAccuracy >= 0 ? loc.altitude : nil
            }
        } catch {
            return
        }
        kick()
    }

    func delete(_ id: String) {
        do { try db.delete(id) } catch {
            lastError = "Couldn't delete: \(error.localizedDescription)"
            return
        }
        kick()
    }

    /// With `undo` (the window's undo manager), Edit → Undo (⌘Z) puts it back.
    func setArchived(_ id: String, _ archived: Bool, undo: UndoManager? = nil) {
        do { try db.setArchived(id, archived) } catch {
            lastError = "Couldn't \(archived ? "archive" : "unarchive"): \(error.localizedDescription)"
            return
        }
        if let undo {
            undo.registerUndo(withTarget: self) { [weak undo] model in
                MainActor.assumeIsolated { model.setArchived(id, !archived, undo: undo) }
            }
            undo.setActionName(archived ? "Archive" : "Unarchive")
        }
        kick()
    }

    /// Removes one photo from a capture, everywhere.
    func deletePhoto(_ attachmentID: String) {
        do { try db.deleteAttachment(attachmentID) } catch {
            lastError = "Couldn't delete photo: \(error.localizedDescription)"
            return
        }
        kick()
    }

    /// Captions a photo now with the local model, replacing any caption it has.
    func describe(_ attachmentID: String) {
        guard describing.insert(attachmentID).inserted else { return }
        Task {
            defer { describing.remove(attachmentID) }
            do {
                try await library.describe(attachmentID)
            } catch {
                lastError = "Couldn't describe: \(error.localizedDescription)"
            }
        }
    }

    /// Writes a note or transcript edit. Sync picks it up on the next pass (or `kick`).
    func edit(_ id: String, _ change: @escaping @Sendable (inout Capture) -> Void) {
        do { try db.updateCapture(id, change) } catch {
            lastError = "Couldn't save: \(error.localizedDescription)"
        }
    }
}
