import GRDB
import SwiftUI

/// The local model that describes photos: the prompt, the model's load state, and a
/// glimpse of the work, enough to see it moving: the photo in progress, the next few
/// pending and the last few described.
struct LibraryView: View {
    let library: LibraryDescriber
    /// The capture of the photo that was clicked.
    @Binding var selection: String?
    /// The database to list from, when it isn't the app's (tests).
    var db: AppDatabase?
    @Environment(MacModel.self) private var model
    /// The next photos with no caption and the latest with one, a few more than are
    /// shown so the one in progress can be left out.
    @State private var pending: [Attachment] = []
    @State private var described: [Attachment] = []
    @State private var current: Attachment?
    @State private var selectedPhoto: String?
    @State private var prompt = LocalModelSettings.prompt
    @State private var arrivals = 0
    @State private var thinking = LocalModelSettings.thinking

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                promptEditor
                modelRow
                group("IN PROGRESS", nil, current.map { [$0] } ?? [])
                group("PENDING", library.remaining, idle(pending))
                group("DESCRIBED", library.described, idle(described))
                if library.total == 0 {
                    Text("No photos yet.").font(Theme.font(13)).foregroundStyle(Theme.muted)
                }
            }
            .padding(16)
        }
        .background(Theme.bg)
        .task { await observe() }
        .task(id: currentID) { await loadCurrent() }
        .task {
            // Ollama unloads the model on its own after a while, so keep asking.
            while !Task.isCancelled {
                await library.refreshModelState()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: MediaStore.fileArrived)) { _ in arrivals += 1 }
    }

    // MARK: Prompt and model

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("PROMPT").label()
                Spacer()
                if prompt != LocalModelSettings.defaultPrompt {
                    Button { prompt = LocalModelSettings.defaultPrompt } label: { Text("RESET").label() }
                        .buttonStyle(.plain)
                        .help("Go back to the built-in prompt")
                }
            }
            TextEditor(text: $prompt)
                .font(Theme.font(12))
                .lineSpacing(3)
                .scrollContentBackground(.hidden)
                .frame(height: 96)
                .padding(8)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("Prompt")
        }
        // Saved as typed: the next photo described uses it, and so does Settings.
        .onChange(of: prompt) { LocalModelSettings.prompt = prompt }
    }

    private var modelRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalModelSettings.model.uppercased()).label().foregroundStyle(Theme.fg)
                    Text(modelLabel).label()
                }
                Spacer()
                small(thinking ? "THINKING ON" : "THINKING OFF") {
                    thinking.toggle()
                    LocalModelSettings.thinking = thinking
                }
                .help("Thinking first is slower and reads text more carefully. Applies from the next photo.")
                small(library.modelState == .loaded || library.modelState == .unloading ? "UNLOAD" : "LOAD") {
                    library.modelState == .loaded ? library.unloadModel() : library.loadModel()
                }
                .disabled(library.modelState == .loading || library.modelState == .unloading)
                if library.running || library.remaining > 0 {
                    small(library.running ? "STOP" : "DESCRIBE ALL") {
                        library.running ? library.stop() : library.start()
                    }
                }
            }
            if let error = library.error {
                Text(error).font(Theme.font(11)).foregroundStyle(Theme.pink).textSelection(.enabled)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg.opacity(0.2), lineWidth: 1))
    }

    private var modelLabel: String {
        let counts = "\(library.described.formatted()) / \(library.total.formatted()) DESCRIBED"
        let state = switch library.modelState {
        case .unknown: "CHECKING…"
        case .ollamaDown: "OLLAMA NOT RUNNING"
        case .unloaded: "NOT LOADED"
        case .loading: "LOADING…"
        case .loaded: library.pinned ? "LOADED · STAYS UNTIL UNLOADED" : "LOADED"
        case .unloading: "UNLOADING…"
        }
        return "\(state) · \(counts)"
    }

    // MARK: Photos

    /// How many of each to show. The headings carry the real counts.
    private static let shown = 5

    /// One photo being described: the run's, else one asked for by hand.
    private var currentID: String? { library.inProgress.sorted().first ?? model.describing.sorted().first }

    private func idle(_ photos: [Attachment]) -> [Attachment] {
        Array(photos.filter { !busy($0.id) }.prefix(Self.shown))
    }

    private func busy(_ id: String) -> Bool {
        library.inProgress.contains(id) || model.describing.contains(id)
    }

    @ViewBuilder private func group(_ title: String, _ count: Int?, _ items: [Attachment]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(count.map { "\(title) · \($0.formatted())" } ?? title).label()
                    Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                }
                ForEach(items) { row($0) }
            }
        }
    }

    private func row(_ photo: Attachment) -> some View {
        let _ = arrivals // re-check which files exist when one lands
        let here = FileManager.default.fileExists(atPath: MediaStore.url(for: photo.localPath).path)
        return HStack(alignment: .top, spacing: 12) {
            PhotoThumb(path: photo.localPath).frame(width: 72, height: 72)
            VStack(alignment: .leading, spacing: 6) {
                Text((photo.takenAt ?? photo.createdAt).formatted(.dateTime.month(.abbreviated).day().year().hour().minute())
                    .uppercased()).label()
                if busy(photo.id) {
                    Text("DESCRIBING…").label().foregroundStyle(Theme.fg)
                }
                if let caption = photo.caption {
                    Text(caption).font(Theme.font(11)).lineSpacing(2).foregroundStyle(Theme.fg)
                        .lineLimit(6).textSelection(.enabled)
                    if let by = photo.captionModel { Text(by.uppercased()).label().opacity(0.7) }
                } else if !here {
                    Text("NOT DOWNLOADED YET").label()
                }
                if let failure = library.failures[photo.id] {
                    Text(failure).font(Theme.font(11)).foregroundStyle(Theme.pink).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if here && !busy(photo.id) {
                small(photo.caption == nil ? "DESCRIBE" : "AGAIN") { model.describe(photo.id) }
            }
        }
        .padding(10)
        .background(Theme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: selectedPhoto == photo.id ? 1.5 : 0))
        .contentShape(Rectangle())
        .onTapGesture {
            selectedPhoto = photo.id
            selection = photo.captureId
        }
    }

    private func small(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.font(10, .bold)).tracking(1.1).padding(.horizontal, 10).frame(minHeight: 28)
        }
        .buttonStyle(OutlineButtonStyle(radius: 8))
    }

    private func observe() async {
        // A few spare, since up to that many may be in progress and left out.
        let limit = Self.shown + 3
        let observation = ValueObservation.tracking { db in
            (try AppDatabase.undescribedPhotos(db, limit: limit), try AppDatabase.recentlyDescribedPhotos(db, limit: limit))
        }
        do {
            for try await value in observation.values(in: (db ?? model.db).writer) {
                (pending, described) = value
            }
        } catch {
            model.lastError = error.localizedDescription
        }
    }

    private func loadCurrent() async {
        guard let id = currentID else { current = nil; return }
        current = try? await (db ?? model.db).writer.read { try Attachment.fetchOne($0, key: id) }
    }
}
