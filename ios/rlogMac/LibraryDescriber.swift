import AppKit
import GRDB
import Observation

/// Captions every photo that has none with the local model, one at a time, newest first:
/// those taken in rlog and those brought in from the photo library. Started and stopped
/// by hand; separate from sync, since each photo takes a minute or two. What's left is
/// whatever has no caption, so it picks up where it stopped.
@Observable
final class LibraryDescriber {
    enum Phase: Equatable {
        case idle
        /// Waiting for Ollama to answer, then for the model to load.
        case starting
        case describing
        /// Every photo left is still downloading from the hub.
        case waitingForFiles
    }

    private(set) var phase = Phase.idle
    private(set) var described = 0
    private(set) var total = 0
    /// Why the last run stopped, or the last photo that failed.
    private(set) var error: String?
    /// Seconds the last photo took.
    private(set) var lastSeconds: Double?

    /// Where the model is, as far as the last check knew.
    enum ModelState: Equatable { case unknown, ollamaDown, unloaded, loading, loaded, unloading }

    private(set) var modelState = ModelState.unknown
    /// Photos being described right now: the run's current one, and any asked for by hand.
    private(set) var inProgress: Set<String> = []
    /// Photos that failed since launch, and why. Cleared when one succeeds.
    private(set) var failures: [String: String] = [:]
    /// Loaded by hand: stays in memory until unloaded by hand, whatever the run does.
    private(set) var pinned = false

    var running: Bool { phase != .idle }
    var remaining: Int { total - described }

    @ObservationIgnored private let db: AppDatabase
    /// Called after each caption, so sync posts it.
    @ObservationIgnored private let onCaption: () -> Void
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var counts: Task<Void, Never>?

    init(db: AppDatabase, onCaption: @escaping () -> Void) {
        self.db = db
        self.onCaption = onCaption
    }

    /// Keeps the counts current, whoever writes the captions.
    func observe() {
        guard counts == nil else { return }
        counts = Task { [weak self, db] in
            let observation = ValueObservation.tracking { try AppDatabase.photoCaptionCounts($0) }
            do {
                for try await value in observation.values(in: db.writer) {
                    self?.described = value.described
                    self?.total = value.total
                }
            } catch {}
        }
    }

    /// The model as Settings has it now, so a prompt edited mid-run applies to the next photo.
    private var local: LocalModel? {
        var m = LocalModel.configured
        if pinned { m?.keepAlive = LocalModel.forever }
        return m
    }

    func start() {
        guard run == nil else { return }
        guard local != nil else {
            error = "No local model in Settings"
            return
        }
        error = nil
        lastSeconds = nil
        phase = .starting
        run = Task { [weak self] in
            await self?.loop()
            if self?.pinned == false, self?.inProgress.isEmpty == true { await LocalModel.configured?.unload() }
            self?.phase = .idle
            self?.run = nil
            await self?.refreshModelState(settled: true)
        }
    }

    func stop() {
        run?.cancel()
    }

    /// Describes one photo now with the local model, replacing any caption it has. Throws
    /// what went wrong.
    func describe(_ attachmentID: String) async throws {
        guard let local else { throw LocalModel.Failure(message: "No local model in Settings") }
        guard inProgress.insert(attachmentID).inserted else { return }
        defer { inProgress.remove(attachmentID) }
        do {
            try await ensureUp(local)
            guard let att = try await db.writer.read({ try Attachment.fetchOne($0, key: attachmentID) }) else { return }
            if modelState != .loaded { modelState = .loading }
            let caption = try await local.describe(MediaStore.url(for: att.localPath))
            try db.setCaption(att.id, caption, model: local.model)
            failures[attachmentID] = nil
            modelState = .loaded
            onCaption()
        } catch {
            failures[attachmentID] = error.localizedDescription
            await refreshModelState(settled: true)
            throw error
        }
    }

    /// Loads the model and keeps it in memory until `unloadModel`.
    func loadModel() {
        guard var local = LocalModel.configured, modelState != .loading else { return }
        local.keepAlive = LocalModel.forever
        pinned = true
        error = nil
        modelState = .loading
        Task {
            do {
                try await ensureUp(local)
                try await local.load()
            } catch {
                self.error = error.localizedDescription
                pinned = false
            }
            await refreshModelState(settled: true)
        }
    }

    func unloadModel() {
        guard let local = LocalModel.configured else { return }
        pinned = false
        modelState = .unloading
        Task {
            await local.unload()
            await refreshModelState(settled: true)
        }
    }

    /// Asks Ollama whether the model is in memory. Unless `settled` (the load or unload
    /// just finished or failed), one that's under way is left showing.
    func refreshModelState(settled: Bool = false) async {
        guard let local = LocalModel.configured else { modelState = .unknown; return }
        let up = await local.isUp()
        let loaded = up ? await local.isLoaded() : false
        if !settled, (modelState == .loading && !loaded) || (modelState == .unloading && loaded) { return }
        modelState = !up ? .ollamaDown : loaded ? .loaded : .unloaded
    }

    private func loop() async {
        do {
            guard let first = local else { return }
            modelState = .loading
            try await ensureUp(first)
            try await first.load()
            modelState = .loaded
            // Failed this run; tried again on the next Start.
            var skipped = Set<String>()
            while !Task.isCancelled {
                guard let local else { return }
                let todo = try await db.writer.read { try AppDatabase.undescribedPhotos($0) }
                    .filter { !skipped.contains($0.id) && !inProgress.contains($0.id) }
                guard !todo.isEmpty else { return }
                guard let next = todo.first(where: {
                    FileManager.default.fileExists(atPath: MediaStore.url(for: $0.localPath).path)
                }) else {
                    phase = .waitingForFiles
                    try await Task.sleep(for: .seconds(20))
                    continue
                }
                phase = .describing
                let began = Date()
                inProgress.insert(next.id)
                defer { inProgress.remove(next.id) }
                do {
                    let caption = try await local.describe(MediaStore.url(for: next.localPath))
                    try db.setCaption(next.id, caption, model: local.model)
                    lastSeconds = Date().timeIntervalSince(began)
                    error = nil
                    failures[next.id] = nil
                    onCaption()
                } catch is CancellationError {
                    return
                } catch let failure as URLError where failure.code == .cancelled {
                    return
                } catch let failure as URLError {
                    // Ollama went away: stop rather than fail every photo in turn.
                    throw failure
                } catch {
                    skipped.insert(next.id)
                    failures[next.id] = error.localizedDescription
                    self.error = error.localizedDescription
                }
            }
        } catch is CancellationError {
        } catch let failure as URLError where failure.code == .cancelled {
        } catch let failure as URLError {
            error = "Ollama stopped answering: \(failure.localizedDescription)"
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Waits for Ollama (opening the app if it's installed and not running) and checks it
    /// has the model.
    private func ensureUp(_ local: LocalModel) async throws {
        if !(await local.isUp()) {
            let app = URL(fileURLWithPath: "/Applications/Ollama.app")
            if FileManager.default.fileExists(atPath: app.path) {
                let quiet = NSWorkspace.OpenConfiguration()
                quiet.activates = false
                _ = try? await NSWorkspace.shared.openApplication(at: app, configuration: quiet)
            }
            var up = false
            for _ in 0..<15 where !up {
                try await Task.sleep(for: .seconds(1))
                up = await local.isUp()
            }
            guard up else {
                throw LocalModel.Failure(message: "Ollama isn't answering at \(local.baseURL.absoluteString)")
            }
        }
        let installed = try await local.installed()
        guard installed.contains(where: { $0 == local.model || $0 == local.model + ":latest" }) else {
            throw LocalModel.Failure(message: "Ollama has no model named \(local.model)")
        }
    }
}
