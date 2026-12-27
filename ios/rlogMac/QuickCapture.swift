import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A note typed on the Mac. Screenshots and other images, pasted or dropped, become its
/// photos; links and text go into the note. Saved as a finished capture and synced right
/// away. Shown in the menu-bar panel (⌃⇧R) and as the New Note sheet (⌘N).
///
/// In the menu-bar panel, ASK sends what's typed to the agent as a question instead, and
/// the answer takes the note's place.
struct QuickCapture: View {
    enum Place { case menuBar, sheet }

    let place: Place
    /// Closes the popover or sheet: after saving, or on Cancel (Esc).
    var onDone: () -> Void = {}
    @Environment(MacModel.self) private var model
    @State private var text = ""
    @State private var photos: [Data] = []
    @State private var dropping = false
    /// The question asked from here and its answer, shown in place of the note.
    @State private var session: AgentSession?
    @State private var sources: [String: CaptureSummary] = [:]

    var body: some View {
        Group {
            if let session { answer(session) } else { note }
        }
        .padding(16)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg)
        .onChange(of: session?.working) { was, now in
            if was == true && now == false { model.askRevision += 1 }
        }
        .task(id: refKey) { await loadSources() }
        .onReceive(NotificationCenter.default.publisher(for: MenuBar.closed)) { _ in
            // Next time it opens for a new note. A running ask carries on, and notifies.
            session = nil
        }
    }

    private var note: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("NEW NOTE").label()
                Spacer()
                SyncButton(sync: model.sync, status: model.syncStatus)
            }
            NoteEditor(text: $text, onImages: { photos += $0 })
                .frame(minHeight: place == .menuBar ? 110 : 160)
                .padding(8)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Type, paste a screenshot or link, or drop files…").font(Theme.font(14)).foregroundStyle(Theme.muted)
                            .padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.teal, lineWidth: dropping ? 2 : 0))
            if !photos.isEmpty { thumbnails }
            HStack(spacing: 12) {
                Button("PHOTO…", action: pickPhotos)
                    .buttonStyle(.plain).font(Theme.font(11, .medium)).tracking(1.2)
                Spacer()
                Button("CANCEL", action: onDone).buttonStyle(.plain).font(Theme.font(11, .medium)).tracking(1.2)
                    .keyboardShortcut(.cancelAction)
                if place == .menuBar, AgentClient.configured != nil {
                    Button("ASK ⇧⌘↵", action: ask)
                        .buttonStyle(ChunkyButtonStyle(fill: Theme.teal, text: Theme.ink, height: 32, fontSize: 11))
                        .frame(width: 92)
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                        .disabled(question.isEmpty || !photos.isEmpty)
                        .help("Ask the agent this instead of saving it")
                }
                Button("SAVE ⌘↵", action: save)
                    .buttonStyle(ChunkyButtonStyle(height: 32, fontSize: 11))
                    .frame(width: place == .menuBar ? 92 : 100)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(empty)
            }
            if place == .menuBar {
                Text("⌃⇧R OPENS THIS FROM ANYWHERE").label()
            }
        }
        .onDrop(of: [.fileURL, .image, .url, .plainText], isTargeted: $dropping) { providers in
            Dropped.load(providers) { images, strings in
                photos += images
                append(strings)
            }
            return true
        }
    }

    private func answer(_ session: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ASK").label()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(session.turns) { turn in
                        TurnView(turn: turn, sources: sources) { s, muted in
                            Button { show(source: s.capture) } label: { CaptureChipLabel(summary: s, muted: muted) }
                                .buttonStyle(.plain)
                                .help("Open this source in rlog")
                        }
                    }
                    if let error = session.connectionError {
                        Text(error).font(Theme.font(12)).foregroundStyle(Theme.pink)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 300)
            HStack(spacing: 12) {
                Button("NEW NOTE") { self.session = nil; MenuBar.shared.focus() }
                    .buttonStyle(.plain).font(Theme.font(11, .medium)).tracking(1.2).fixedSize()
                if let id = session.id {
                    Rectangle().fill(Theme.fg.opacity(0.3)).frame(width: 1, height: 12)
                    Button("OPEN ↗") {
                        onDone()
                        AskNotifier.shared.onOpen(id)
                    }
                    .buttonStyle(.plain).font(Theme.font(11, .medium)).tracking(1.2).fixedSize()
                    .help("Open in rlog, to follow up")
                }
                Spacer(minLength: 0)
                if session.working {
                    Button("STOP") { session.stop() }
                        .buttonStyle(ChunkyButtonStyle(fill: Theme.pink, text: Theme.ink, height: 32, fontSize: 11))
                        .frame(width: 80)
                }
                Button("CLOSE", action: onDone)
                    .buttonStyle(ChunkyButtonStyle(height: 32, fontSize: 11))
                    .frame(width: 80)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private var thumbnails: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(photos.enumerated()), id: \.offset) { i, data in
                    if let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .topTrailing) {
                                Button { photos.remove(at: i) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.fg)
                                }
                                .buttonStyle(.plain).padding(2)
                            }
                    }
                }
            }
        }
    }

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && photos.isEmpty }

    private func append(_ strings: [String]) {
        let add = strings.filter { !$0.isEmpty }
        guard !add.isEmpty else { return }
        text = ([text.trimmingCharacters(in: .newlines)] + add).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func save() {
        guard !empty, model.addNote(text, photos: photos) else { return }
        text = ""
        photos = []
        onDone()
    }

    private var question: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func ask() {
        guard !question.isEmpty, photos.isEmpty, let client = AgentClient.configured else { return }
        let s = AgentSession(client: client)
        s.ask(question)
        session = s
        text = ""
    }

    /// A chip in the answer: bring the main window forward on that capture.
    private func show(source: Capture) {
        onDone()
        model.openSource = source
        AppDelegate.showMainWindow()
    }

    private var refKey: [String] {
        (session?.turns ?? []).flatMap { AgentAnswer.refs(in: AgentAnswer.parse($0.answer, streaming: true)) }
    }

    private func loadSources() async {
        let missing = refKey.filter { sources[$0] == nil }
        guard !missing.isEmpty else { return }
        let found = try? await model.db.writer.read { db in try AppDatabase.captures(db, idPrefixes: missing) }
        for s in found ?? [] { sources[String(s.id.prefix(AgentAnswer.prefixLength))] = s }
    }

    private func pickPhotos() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        MenuBar.shared.picking = true
        let picked = panel.runModal() == .OK
        MenuBar.shared.picking = false
        if place == .menuBar { MenuBar.shared.focus() }
        guard picked else { return }
        photos += panel.urls.compactMap { ImageFile.jpeg(at: $0) }
    }
}

/// What a drop or paste carries: images (files, or data such as a screenshot) as JPEGs,
/// and links or text as strings.
enum Dropped {
    static func load(_ providers: [NSItemProvider], _ done: @escaping @MainActor ([Data], [String]) -> Void) {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    let jpeg = ImageFile.jpeg(at: url)
                    Task { @MainActor in
                        // A file that isn't an image: note where it is.
                        if let jpeg { done([jpeg], []) } else { done([], [url.path]) }
                    }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, let jpeg = ImageFile.jpeg(from: data) else { return }
                    Task { @MainActor in done([jpeg], []) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in done([], [url.absoluteString]) }
                }
            } else if p.canLoadObject(ofClass: String.self) {
                _ = p.loadObject(ofClass: String.self) { s, _ in
                    guard let s else { return }
                    Task { @MainActor in done([], [s]) }
                }
            }
        }
    }

    /// Whether the pasteboard has an image, without decoding it (for enabling Paste).
    /// `videos` counts video files too, which a note takes and a capture doesn't.
    static func hasImages(on pb: NSPasteboard, videos: Bool = false) -> Bool {
        if pb.availableType(from: [.png, .tiff]) != nil { return true }
        return pb.canReadObject(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier] + (videos ? [UTType.movie.identifier] : []),
        ])
    }

    /// Images on the pasteboard: image files copied in Finder, or image data (a screenshot
    /// taken with ⌃ held, a copied image).
    static func images(on pb: NSPasteboard) -> [Data] {
        let files = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty { return files.compactMap { ImageFile.jpeg(at: $0) } }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pb.data(forType: type), let jpeg = ImageFile.jpeg(from: data) { return [jpeg] }
        }
        return []
    }
}

/// A plain-text editor in the app's font that hands pasted images to `onImages` instead
/// of ignoring them, and leaves file drops to the view around it.
struct NoteEditor: NSViewRepresentable {
    @Binding var text: String
    let onImages: ([Data]) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let note = NoteTextView(frame: .zero)
        note.minSize = .zero
        note.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        note.isVerticallyResizable = true
        note.isHorizontallyResizable = false
        note.autoresizingMask = [.width]
        note.textContainer?.widthTracksTextView = true
        scroll.documentView = note
        note.onImages = onImages
        note.delegate = context.coordinator
        note.isRichText = false
        note.allowsUndo = true
        note.drawsBackground = false
        note.font = NSFont(name: "JetBrains Mono", size: 14) ?? .monospacedSystemFont(ofSize: 14, weight: .regular)
        note.textColor = NSColor(Theme.fg)
        note.insertionPointColor = NSColor(Theme.fg)
        note.textContainerInset = NSSize(width: 0, height: 0)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        note.defaultParagraphStyle = style
        note.typingAttributes[.paragraphStyle] = style
        // Text and links only; files and images fall through to the drop handler outside.
        note.unregisterDraggedTypes()
        note.registerForDraggedTypes([.string])
        note.string = text
        DispatchQueue.main.async { note.window?.makeFirstResponder(note) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let note = scroll.documentView as! NoteTextView
        note.onImages = onImages
        if note.string != text { note.string = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ n: Notification) {
            text.wrappedValue = (n.object as? NSTextView)?.string ?? ""
        }
    }
}

final class NoteTextView: NSTextView {
    var onImages: ([Data]) -> Void = { _ in }
    /// The clipboard; tests use their own.
    var pasteboard = NSPasteboard.general

    override func paste(_ sender: Any?) {
        let images = Dropped.images(on: pasteboard)
        if images.isEmpty { super.pasteAsPlainText(sender) } else { onImages(images) }
    }

    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }

    /// A plain-text view only enables Paste when there's text to paste, so with just a
    /// screenshot on the clipboard ⌘V would do nothing.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:)),
           Dropped.hasImages(on: pasteboard) { return true }
        return super.validateUserInterfaceItem(item)
    }
}
