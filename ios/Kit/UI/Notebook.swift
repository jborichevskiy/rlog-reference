import GRDB
import SwiftUI
import PhotosUI

struct NotesList: View {
    let db: AppDatabase
    let selection: NoteTarget?
    let open: (NoteTarget) -> Void
    /// Opens a note in a window of its own, where the platform has those.
    var popOut: ((NoteTarget) -> Void)? = nil
    @State private var query = ""
    @State private var created = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var notes: [Capture] = []
    @State private var error: String?

    var body: some View {
        VStack(spacing: 12) {
            #if os(macOS)
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search notes", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                }
            }.padding(12).background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            #endif
            HStack {
                Picker("Sort", selection: $created) {
                    Text("Recently edited").tag(false)
                    Text("Recently created").tag(true)
                }.labelsHidden().fixedSize()
                Spacer()
                Button { open(.init(id: newID(), day: nil)) } label: {
                    Label("New note", systemImage: "square.and.pencil")
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if notes.isEmpty { Text(error ?? (query.isEmpty ? "No notes yet." : "No matches.")).padding() }
                    ForEach(notes) { note in
                        Button { open(.init(id: note.id, day: note.dailyDate)) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    if note.dailyDate != nil { Image(systemName: "calendar") }
                                    Text(note.noteName).font(Theme.font(15, .medium)).lineLimit(1)
                                    Spacer()
                                    SyncIndicator(mark: .pending(nil))
                                        .opacity(note.needsSync ? 1 : 0)
                                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: note.needsSync)
                                }
                                Text(note.text ?? "").lineLimit(2).foregroundStyle(Theme.muted)
                                let timestamp = created ? note.createdAt : note.updatedAt
                                let sameDay = note.dailyDate != nil && note.dailyDate == NoteTarget.localDay(timestamp)
                                Text(timestamp.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened))
                                    .font(Theme.font(11)).foregroundStyle(Theme.muted)
                            }
                            .padding(12).contentShape(Rectangle())
                            .background(selection?.id == note.id ? Theme.surface : .clear,
                                        in: RoundedRectangle(cornerRadius: 10))
                        }
                        #if os(macOS)
                        // The first click has already selected it; the second moves it out.
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            popOut?(.init(id: note.id, day: note.dailyDate))
                        })
                        #endif
                        .contextMenu {
                            if let popOut {
                                Button("Open in New Window") { popOut(.init(id: note.id, day: note.dailyDate)) }
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .buttonStyle(.plain).font(Theme.font(13)).padding(16)
        .foregroundStyle(Theme.fg).background(Theme.bg)
        .task(id: "\(created)|\(query)") {
            let q = query, order = created
            do {
                let observation = ValueObservation.tracking { try AppDatabase.notes($0, query: q, byCreation: order) }
                for try await rows in observation.values(in: db.writer) { notes = rows }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct NotebookEditor: View {
    let db: AppDatabase
    let target: NoteTarget
    let sync: SyncEngine
    let syncStatus: SyncEngine.Status
    let openNote: (NoteTarget) -> Void
    let openCapture: (String) -> Void
    var textOnly = false
    var exitFocus: () -> Void = {}
    var bodyFocusRequest: UUID? = nil
    /// Moves this note to a window of its own. Nil where it already has one, or can't.
    var popOut: (() -> Void)? = nil
    /// Called once the note has been deleted, to close whatever is showing it.
    var onDeleted: (() -> Void)? = nil
    @State private var confirmDelete = false
    /// Set by Delete, after which nothing more is saved or read into this editor.
    @State private var deleted = false
    @State private var saved: Capture?
    /// Typed but not yet written. Writing waits for a pause, so a keystroke costs no database work.
    @State private var dirty = false
    @State private var dirtySince: Date?
    @State private var writing: Task<Void, Never>?
    /// Written once typing stops for this long, or this long after the first unwritten keystroke.
    private static let pause = 2.0, longest = 15.0
    @State private var title = ""
    @State private var text = ""
    @State private var ready = false
    @State private var error: String?
    @State private var photos: [Attachment] = []
    @State private var links: [CaptureSummary] = []
    @State private var pending: Task<Void, Never>?

    @State private var handle = EditorHandle()
    @State private var picking = false
    #if os(iOS)
    @State private var picked: [PhotosPickerItem] = []
    #endif
    @State private var blogBusy = false
    @State private var blogNote: String?
    @State private var post: APIClient.PostStatus?
    @Environment(\.openURL) private var openURL
    @State private var mobileFocus = false
    @State private var startWriting = false
    @State private var customSize: Int?
    @AppStorage("notes.typewriter") private var typewriter = false

    private var focused: Bool { textOnly || mobileFocus }
    #if os(macOS)
    private let spacing: CGFloat = 12
    #else
    private let spacing: CGFloat = 6
    #endif
    private var sizeKey: String { "notes.fontSize." + target.id }
    private var size: Int {
        if let customSize { return customSize }
        #if os(macOS)
        let fallback = 18
        #else
        let fallback = 16
        #endif
        return UserDefaults.standard.object(forKey: sizeKey) as? Int ?? fallback
    }

    private func resize(_ delta: Int) {
        let value = min(40, max(10, size + delta))
        UserDefaults.standard.set(value, forKey: sizeKey)
        customSize = value
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if !focused {
                Button { picking = true } label: {
                    Label("Add photo", systemImage: "photo").frame(minWidth: 30, minHeight: 32).contentShape(Rectangle())
                }
                .help("Add a photo at the cursor")
            }
            Menu {
                Button("Larger text") { resize(1) }.disabled(size >= 40)
                Button("Smaller text") { resize(-1) }.disabled(size <= 10)
                Button("Reset size (currently \(size) pt)") {
                    UserDefaults.standard.removeObject(forKey: sizeKey)
                    customSize = nil
                }
                Divider()
                Toggle("Typewriter mode", isOn: $typewriter)
                #if os(iOS)
                Button(mobileFocus ? "Exit focus mode" : "Enter focus mode") { mobileFocus.toggle() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                #endif
            } label: {
                Label("Writing options", systemImage: "textformat").frame(minWidth: 32, minHeight: 32)
            }.menuStyle(.borderlessButton).fixedSize()
            if !focused, let popOut {
                Button(action: popOut) {
                    Label("Open in New Window", systemImage: "macwindow.on.rectangle")
                        .frame(minWidth: 30, minHeight: 32).contentShape(Rectangle())
                }
                .help("Open in a new window (⇧⌘O)")
            }
            if !focused {
                Button { previewOnBlog() } label: {
                    Label("Preview on blog", systemImage: "newspaper")
                        .frame(minWidth: 30, minHeight: 32).contentShape(Rectangle())
                }
                .help("Preview as a blog post").disabled(blogBusy || saved == nil).opacity(blogBusy ? 0.4 : 1)
                Button { publish() } label: {
                    Label("Publish to blog", systemImage: "paperplane")
                        .frame(minWidth: 30, minHeight: 32).contentShape(Rectangle())
                }
                .help("Open a pull request on the blog").disabled(blogBusy || saved == nil).opacity(blogBusy ? 0.4 : 1)
                // Not a daily note: its id is its date, and a deleted id can't be written to again.
                if target.day == nil {
                    Button { confirmDelete = true } label: {
                        Label("Delete note", systemImage: "trash").frame(minWidth: 30, minHeight: 32).contentShape(Rectangle())
                    }
                    .help("Delete this note everywhere").disabled(saved == nil)
                    .confirmationDialog("Delete this note everywhere?", isPresented: $confirmDelete) {
                        Button("Delete Everywhere", role: .destructive, action: delete)
                    } message: {
                        Text("It goes from this device, the hub and your other devices, with its photos. This can’t be undone.")
                    }
                }
                SyncButton(sync: sync, status: syncStatus, mark: .note(saved, photos: photos, status: syncStatus))
            }
        }.labelStyle(.iconOnly).buttonStyle(.plain).font(.body).foregroundStyle(Theme.muted)
    }

    @ViewBuilder private var heading: some View {
        if let day = target.day {
            Text(day).accessibilityAddTraits(.isHeader)
            Spacer()
        } else {
            TextField("Untitled", text: Binding(get: { title }, set: { title = $0; edited() }))
                .textFieldStyle(.plain)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            #if os(macOS)
            HStack(spacing: 6) {
                if focused { Spacer() } else { heading }
                controls
            }.font(Theme.font(21, .medium))
            if !focused { Divider() }
            #else
            // The title sits in the bar beside the back button; the controls get their own row.
            HStack(spacing: 6) { Spacer(); controls }.font(Theme.font(19))
            #endif
            let body = Binding(get: { text }, set: { text = $0; edited() })
            let embedded = Dictionary(photos.filter { $0.kind == .photo }.map { ($0.id.lowercased(), $0.localPath) }) { first, _ in first }
            #if os(macOS)
            MarkdownEditor(text: body, textOnly: textOnly, exitFocus: exitFocus,
                           focusRequest: ready ? bodyFocusRequest : nil,
                           size: CGFloat(size), typewriter: typewriter, resize: resize,
                           photos: embedded, onPhotos: store, handle: handle,
                           noteNames: { typed in
                               (try? db.writer.read { try AppDatabase.noteNames($0, matching: typed, excluding: target.id) }) ?? []
                           },
                           openLink: follow,
                           linkExists: { name in (try? db.writer.read { try AppDatabase.linkResolves($0, name: name) }) ?? true })
            #else
            NoteTextEditor(text: body, size: CGFloat(size), typewriter: typewriter, resize: resize,
                           photos: embedded, onPhotos: store, handle: handle, focus: startWriting)
            #endif
            if !focused && !links.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(links) { link in
                            Button {
                                if link.capture.kind == "note" {
                                    openNote(.init(id: link.id, day: link.capture.dailyDate))
                                } else { openCapture(link.id) }
                            } label: {
                                Label(String(link.capture.noteName.prefix(26)), systemImage: "link")
                            }
                            ForEach(link.attachments.filter { $0.kind == .photo }) { photo in
                                Button { save(photo) } label: {
                                    PhotoThumb(path: photo.localPath).frame(width: 54, height: 48)
                                        .overlay(alignment: .bottomTrailing) { Image(systemName: "plus.circle.fill") }
                                }.accessibilityLabel("Embed photo")
                            }
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).foregroundStyle(Theme.pink) }
            if let blogNote { Text(blogNote).font(Theme.font(12)).foregroundStyle(Theme.muted) }
            if let pr = post?.pr {
                HStack(spacing: 14) {
                    if let url = URL(string: pr.url) { Link("PR #\(pr.number)" + (pr.state.map { $0 == "open" ? "" : " · \($0)" } ?? ""), destination: url) }
                    switch post?.build {
                    case "ready":
                        if let url = post?.preview.flatMap(URL.init(string:)) { Link("Preview ready", destination: url) }
                    case "failed": Text("Build failed").foregroundStyle(Theme.pink)
                    case "building": Text("Building…").foregroundStyle(Theme.muted)
                    default: EmptyView()
                    }
                }.font(Theme.font(12)).tint(Theme.teal)
            }
        }
        #if os(iOS)
        .toolbar(mobileFocus ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 0) { heading }
                    .font(Theme.font(18, .medium)).foregroundStyle(Theme.fg)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .disabled(!ready).padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 10)
        #else
        .disabled(!ready).padding(18)
        #endif
        .foregroundStyle(Theme.fg).background(Theme.bg)
        #if os(macOS)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            handle.insertPhotos(urls.compactMap { url in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return IncomingPhoto(file: url)
            })
        }
        #else
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images, preferredItemEncoding: .current)
        .onChange(of: picked) {
            let items = picked
            guard !items.isEmpty else { return }
            picked = []
            Task {
                var found: [IncomingPhoto] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self), let photo = IncomingPhoto(data) { found.append(photo) }
                }
                handle.insertPhotos(found)
            }
        }
        #endif
        .onDisappear {
            flush()
            try? db.pruneNotePhotos(target.id)
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in flush() }
        #else
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in flush() }
        #endif
        .task {
            do {
                let id = target.id
                let observation = ValueObservation.tracking { db in
                    (try Capture.fetchOne(db, key: id), try Attachment.filter(Attachment.Columns.captureId == id).fetchAll(db))
                }
                for try await (row, media) in observation.values(in: db.writer) {
                    guard error == nil, !deleted else { continue }
                    // Ignore queued observations superseded by synchronous typing.
                    let beforeRead = saved
                    guard try await db.writer.read({ try Capture.fetchOne($0, key: id) }) == row,
                          beforeRead == saved else { continue }
                    if ready && saved != nil && row == nil {
                        error = "Deleted elsewhere. Further edits will be saved as a recovery copy."
                        continue
                    }
                    // A note that's just been created opens with the cursor in it.
                    if !ready, row == nil, target.day == nil { startWriting = true }
                    // Not over writing that hasn't been saved yet. If the row really changed
                    // underneath, that save finds out and keeps both.
                    if !ready || (saved != row && !dirty) {
                        saved = row
                        title = row?.title ?? ""
                        text = row?.text ?? ""
                    }
                    photos = media
                    ready = true
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task {
            try? db.pruneNotePhotos(target.id)
            // A note that was published before shows its pull request.
            if let now = try? await api?.postStatus(note: target.id), now.pr != nil { post = now }
        }
        .task(id: text) {
            let source = text
            do {
                try await Task.sleep(for: .milliseconds(180))
                let matches = try await db.writer.read { try AppDatabase.noteLinks($0, text: source) }
                if !Task.isCancelled { links = matches }
            } catch { if !Task.isCancelled { links = [] } }
        }
    }

    /// Opens this note as a post on the hub's preview of the blog. The page follows the
    /// note from then on, reloading itself as edits sync.
    private func previewOnBlog() {
        flush()
        guard let id = saved?.id, !blogBusy else { return }
        guard let base = SyncSettings.serverURL, case let token = SyncSettings.token, !token.isEmpty else {
            blogNote = "Server not configured"
            return
        }
        blogBusy = true
        blogNote = nil
        Task {
            await sync.kick(force: true)
            defer { blogBusy = false }
            let api = APIClient(baseURL: base, token: token)
            do {
                var tries = 0
                while true {
                    do {
                        let post = try await api.previewPost(note: id)
                        blogNote = post.running ? post.problems.first : "The blog preview isn’t running on the hub."
                        if post.running, let url = URL(string: post.url) { openURL(url) }
                        return
                    } catch let e as APIClient.HTTPError where e.status == 404 && tries < 5 {
                        // A new note: give its first push a moment to land.
                        tries += 1
                        try await Task.sleep(for: .seconds(1))
                    }
                }
            } catch {
                blogNote = (error as? APIClient.HTTPError)?.reason ?? error.localizedDescription
            }
        }
    }

    private var api: APIClient? {
        guard let base = SyncSettings.serverURL, case let token = SyncSettings.token, !token.isEmpty else { return nil }
        return APIClient(baseURL: base, token: token)
    }

    /// Opens or updates this note's pull request on the blog, then follows Cloudflare's
    /// preview build of it. Merging the pull request on GitHub is what puts it on the site.
    private func publish() {
        flush()
        guard let id = saved?.id, !blogBusy else { return }
        guard let api else { blogNote = "Server not configured"; return }
        blogBusy = true
        blogNote = "Publishing…"
        Task {
            await sync.kick(force: true)
            do {
                // Let a pending edit reach the hub first.
                try await Task.sleep(for: .seconds(2))
                let out = try await api.publishPost(note: id)
                blogBusy = false
                blogNote = out.changed == false ? "The blog already has this version." : nil
                post = out
                guard out.changed != false, out.pr != nil else { return }
                post?.build = "building"
                // Cloudflare takes a minute or two.
                for _ in 0..<60 {
                    try await Task.sleep(for: .seconds(5))
                    guard saved?.id == id else { return }
                    let now = try await api.postStatus(note: id)
                    if now.build == "ready" || now.build == "failed" { post = now; return }
                }
            } catch {
                blogBusy = false
                if !Task.isCancelled { blogNote = (error as? APIClient.HTTPError)?.reason ?? error.localizedDescription }
            }
        }
    }

    /// Files for pictures the editor has just embedded. The edit that embedded them has
    /// been saved, so the note exists.
    private func store(_ items: [(id: String, photo: IncomingPhoto)]) {
        flush()
        guard let id = saved?.id else { error = "Couldn’t add the photo: the note wasn’t saved."; return }
        do {
            for item in items { try db.addNotePhoto(item.photo, id: item.id, to: id) }
            if let row = try db.writer.read({ try Capture.fetchOne($0, key: id) }) { saved = row }
        } catch { self.error = "Couldn’t add the photo. " + error.localizedDescription }
    }

    /// Opens the note a `[[name]]` points at. A day with no note yet opens as that day's
    /// daily note, which is only created once written in. False when there's nothing to open.
    private func follow(_ name: String) -> Bool {
        if let found = try? db.writer.read({ try AppDatabase.note($0, named: name) }) {
            if found.id != target.id { openNote(.init(id: found.id, day: found.dailyDate)) }
            return true
        }
        guard let day = ObsidianImport.day(named: name) else { return false }
        openNote(.daily(day))
        return true
    }

    /// Deletes the note for good, here and (through sync) everywhere else.
    private func delete() {
        guard let id = saved?.id else { return }
        pending?.cancel()
        writing?.cancel()
        dirty = false
        do {
            try db.delete(id)
            deleted = true
            Task { await sync.kick(force: true) }
            onDeleted?()
        } catch { self.error = "Couldn’t delete. " + error.localizedDescription }
    }

    /// Something was typed. A note that doesn't exist yet is written at once, so it does;
    /// after that, writing waits for a pause.
    private func edited() {
        guard saved != nil else { return save() }
        dirty = true
        let since = dirtySince ?? Date()
        dirtySince = since
        let wait = max(0, min(Self.pause, Self.longest - Date().timeIntervalSince(since)))
        writing?.cancel()
        writing = Task {
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { save() }
        }
    }

    /// Writes anything typed and not yet saved, now: before leaving the note or acting on it.
    private func flush() {
        if dirty { save() }
    }

    private func save(_ photo: Attachment? = nil) {
        guard !deleted else { return }
        writing?.cancel()
        dirty = false
        dirtySince = nil
        do {
            let row = try db.saveNote(target, previous: saved, title: title, text: text, photo: photo)
            saved = row
            error = nil
            guard let row else { return }
            if photo != nil { text = row.text ?? "" }
            if row.id != target.id { openNote(.init(id: row.id, day: nil)) }
            pending?.cancel()
            pending = Task {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { await sync.kick() }
            }
        } catch { self.error = "Couldn’t save locally. " + error.localizedDescription }
    }
}
