import GRDB
import MapKit
import PhotosUI
import SwiftUI
import UIKit

/// One capture, opened from History: note and transcript first, then audio, photos and
/// location, each copyable or shareable. Note and transcript read as plain text; tap one to
/// edit it. Each edit is written locally right away (bumping `updatedAt`) and goes out with
/// the next sync, where the hub merges it with edits made on other devices. Photos open full
/// screen, and more can be added from the camera or library.
struct CaptureDetailView: View {
    let captureID: String
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var capture: Capture?
    @State private var attachments: [Attachment] = []
    @State private var note = ""
    @State private var transcript = ""
    @State private var loaded = false
    @State private var copied: String?
    @State private var editing: Field?
    @FocusState private var focus: Field?
    @State private var viewing: Int?
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var deleting: Attachment?

    enum Field { case note, transcript }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    BackLink()
                    Spacer()
                    if let c = capture, c.status == .done {
                        Button {
                            let archiving = c.archivedAt == nil
                            model.setArchived(c.id, archiving)
                            // Archiving is a "done with this": back to the list it came from.
                            if archiving { dismiss() }
                        } label: {
                            smallLabel(c.archivedAt == nil ? "ARCHIVE" : "UNARCHIVE")
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                }
                if let c = capture {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(c.createdAt.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                            .uppercased()).label()
                        PageTitle(text: c.createdAt.clock)
                    }
                    noteSection
                    if audio != nil { transcriptSection(c) }
                    if let audio { audioSection(audio) }
                    photoSection
                    if c.isTrack {
                        trackSection(c)
                    } else if let lat = c.lat, let lon = c.lon {
                        locationSection(c, lat: lat, lon: lon)
                    }
                    Button { copy(fullText(c), as: "ALL") } label: {
                        Text(copied == "ALL" ? "COPIED" : "COPY ALL")
                            .font(Theme.font(12, .medium)).tracking(1.2)
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .buttonStyle(OutlineButtonStyle(radius: 10))
                } else if loaded {
                    Text("This capture is gone.").font(Theme.font(14)).foregroundStyle(Theme.muted)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: note) { _, value in save { $0.text = value.isEmpty ? nil : value } }
        // Empty string, not nil: a nil transcript means "not transcribed yet" and would be redone.
        .onChange(of: transcript) { _, value in
            guard capture?.transcript != nil else { return }
            save { $0.transcript = value }
        }
        .onDisappear { Task { await model.sync.kick(force: true) } }
        .onChange(of: focus) { _, value in if value == nil { editing = nil } }
        .fullScreenCover(item: Binding(get: { viewing.map(Viewing.init) }, set: { viewing = $0?.index })) { v in
            PhotoViewer(paths: photos.map(\.localPath), index: v.index)
        }
        .confirmationDialog("Delete this photo from rlog, on every device?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete photo", role: .destructive) {
                guard let photo = deleting else { return }
                // The last thing in a capture takes the capture with it.
                let last = attachments.count == 1 && note.isEmpty && transcript.isEmpty
                model.deletePhoto(photo.id)
                if last { dismiss() }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { model.addPhoto($0, to: captureID, fromCamera: true) }.ignoresSafeArea()
        }
        .photosPicker(isPresented: $showLibrary, selection: $pickerItems, maxSelectionCount: 20, matching: .images)
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            pickerItems = []
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        model.addPhoto(image, to: captureID)
                    }
                }
            }
        }
        .task(id: captureID) {
            let id = captureID
            let observation = ValueObservation.tracking { db in
                (try Capture.fetchOne(db, key: id),
                 try Attachment.filter(Attachment.Columns.captureId == id).order(Attachment.Columns.createdAt).fetchAll(db))
            }
            do {
                for try await (c, atts) in observation.values(in: model.db.writer) {
                    capture = c
                    attachments = atts
                    // Don't clobber what's being typed; do pick up a transcript that just arrived.
                    if !loaded || focus == nil {
                        note = c?.text ?? ""
                        transcript = c?.transcript ?? ""
                    }
                    loaded = true
                }
            } catch {
                model.show(error)
            }
        }
    }

    private var photos: [Attachment] { attachments.filter { $0.kind == .photo } }
    private var audio: Attachment? { attachments.first { $0.kind == .audio } }

    // MARK: Sections

    private var photoSection: some View {
        section("PHOTOS") {
            Button { showCamera = true } label: { smallLabel("+ CAMERA") }
                .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
            Button { showLibrary = true } label: { smallLabel("+ LIBRARY") }
        } content: {
            ForEach(Array(photos.enumerated()), id: \.element.id) { i, photo in
                CapturePhoto(path: photo.localPath)
                    .contentShape(Rectangle())
                    .onTapGesture { viewing = i }
                    .contextMenu {
                        Button("Copy as JPEG", systemImage: "doc.on.doc") {
                            let url = MediaStore.url(for: photo.localPath)
                            Task {
                                guard let jpeg = await Task.detached(operation: { ImageFile.asJPEG(at: url) }).value else { return }
                                UIPasteboard.general.setData(jpeg, forPasteboardType: "public.jpeg")
                            }
                        }
                        ShareLink(item: MediaStore.url(for: photo.localPath))
                        Button("Delete photo", systemImage: "trash", role: .destructive) { deleting = photo }
                    }
                if let caption = photo.caption {
                    Text(caption)
                        .font(Theme.font(12)).lineSpacing(3).foregroundStyle(Theme.muted)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func audioSection(_ audio: Attachment) -> some View {
        section("AUDIO") {
            ShareLink(item: MediaStore.url(for: audio.localPath)) { smallLabel("SHARE") }
        } content: {
            AudioPlayerRow(url: MediaStore.url(for: audio.localPath), duration: audio.durationS ?? 0)
        }
    }

    /// A track's path and the logs made along it, with its length and time.
    private func trackSection(_ c: Capture) -> some View {
        section("TRACK") {
            TrackMap(track: c)
                .frame(height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 10) {
                if c.isRecordingTrack {
                    Text("RECORDING").foregroundStyle(Theme.pink)
                } else {
                    if let meters = c.distanceM { Text(Track.miles(meters)) }
                    if let end = c.endedAt { Text(Track.clock(end.timeIntervalSince(c.createdAt))) }
                    Spacer()
                    if let end = c.endedAt { Text("\(c.createdAt.clock) – \(end.clock)").foregroundStyle(Theme.muted) }
                }
            }
            .font(Theme.font(12))
            .monospacedDigit()
        }
    }

    private func locationSection(_ c: Capture, lat: Double, lon: Double) -> some View {
        let coords = String(format: "%.6f, %.6f", lat, lon)
        let point = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        return section("LOCATION") {
            copyButton(coords, id: "LOC")
        } content: {
            Map(initialPosition: .region(MKCoordinateRegion(
                center: point, latitudinalMeters: 600, longitudinalMeters: 600))) {
                Marker("", coordinate: point).tint(Theme.pink)
            }
            .allowsHitTesting(false)
            .frame(height: 180)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .onTapGesture {
                if let url = URL(string: "maps://?ll=\(lat),\(lon)&q=\(lat),\(lon)") { openURL(url) }
            }
            HStack(spacing: 10) {
                Text(coords).textSelection(.enabled)
                Spacer()
                if let acc = c.hAccuracy { Text(String(format: "±%.0f m", acc)).foregroundStyle(Theme.muted) }
                if let alt = c.altitude { Text(String(format: "%.0f m alt", alt)).foregroundStyle(Theme.muted) }
            }
            .font(Theme.font(12))
            .monospacedDigit()
        }
    }

    private var noteSection: some View {
        section("NOTE") {
            if !note.isEmpty { copyButton(note, id: "NOTE") }
        } content: {
            editable(.note, placeholder: "Add a note…", text: $note)
        }
    }

    @ViewBuilder private func transcriptSection(_ c: Capture) -> some View {
        section("TRANSCRIPT") {
            if !transcript.isEmpty { copyButton(transcript, id: "TRANSCRIPT") }
        } content: {
            if c.transcript == nil {
                // Not editable yet: the transcriber only fills in a missing transcript.
                Text("Transcribing…").font(Theme.font(13)).italic().foregroundStyle(Theme.muted)
            } else {
                editable(.transcript, placeholder: "No speech found.", text: $transcript)
            }
        }
    }

    // MARK: Building blocks

    private func section(_ title: String, @ViewBuilder trailing: () -> some View = { EmptyView() },
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(title).label()
                Rectangle().fill(Theme.fg.opacity(0.2)).frame(height: 1)
                trailing()
            }
            content()
        }
    }

    /// Plain text to read; a tap turns it into an editor until the keyboard goes away.
    @ViewBuilder private func editable(_ field: Field, placeholder: String, text: Binding<String>) -> some View {
        if editing == field {
            TextField(placeholder, text: text, axis: .vertical)
                .font(Theme.font(15))
                .lineSpacing(5)
                .focused($focus, equals: field)
                .onAppear { focus = field }
                .padding(12)
                .frame(minHeight: 60, alignment: .topLeading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg.opacity(0.3), lineWidth: 1.5))
        } else {
            Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue)
                .font(Theme.font(15))
                .lineSpacing(5)
                .foregroundStyle(text.wrappedValue.isEmpty ? Theme.muted : Theme.fg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onTapGesture { editing = field }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Edit")
        }
    }

    private func copyButton(_ text: String, id: String) -> some View {
        Button { copy(text, as: id) } label: { smallLabel(copied == id ? "COPIED" : "COPY") }
    }

    private func smallLabel(_ title: String) -> some View {
        Text(title)
            .font(Theme.font(10, .medium)).tracking(1.1)
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(Theme.fg)
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fg.opacity(0.5), lineWidth: 1))
            .contentShape(Rectangle())
    }

    // MARK: Actions

    private func copy(_ text: String, as id: String) {
        UIPasteboard.general.string = text
        copied = id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copied == id { copied = nil }
        }
    }

    /// Writes only real changes, so opening a capture doesn't mark it dirty.
    private func save(_ change: @escaping @Sendable (inout Capture) -> Void) {
        guard loaded, var c = capture else { return }
        let before = c
        change(&c)
        guard c.text != before.text || c.transcript != before.transcript else { return }
        do {
            try model.db.updateCapture(captureID, change)
        } catch {
            model.show(error, "Couldn't save")
        }
    }

    private func fullText(_ c: Capture) -> String {
        var parts = [c.createdAt.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
            + " " + c.createdAt.clock]
        if c.isTrack { parts.append(c.trackSummary) }
        if let lat = c.lat, let lon = c.lon { parts.append(String(format: "%.6f, %.6f", lat, lon)) }
        if !note.isEmpty { parts.append(note) }
        if !transcript.isEmpty { parts.append(transcript) }
        return parts.joined(separator: "\n\n")
    }
}

/// Which photo is open full screen.
private struct Viewing: Identifiable {
    let index: Int
    var id: Int { index }
}
