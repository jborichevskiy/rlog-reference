import AppKit
import GRDB
import MapKit
import SwiftUI

/// One capture: photos, audio, transcript, location and note. Note and transcript are
/// editable; each edit is saved locally right away and goes out with the next sync, where
/// the hub merges it with edits made elsewhere. Edits pulled from other devices show up
/// here live, except in a field you're typing in.
struct MacCaptureDetail: View {
    let captureID: String
    /// Inside another list (Review): no scrolling of its own, and its actions sit in the
    /// card instead of the window's toolbar.
    var embedded = false
    /// Embedded: clicking the time closes the capture back to its row.
    var close: (() -> Void)?
    @Environment(MacModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var summary: CaptureSummary?
    @State private var loaded = false
    @State private var note = ""
    @State private var transcript = ""
    @State private var confirmDelete = false
    /// Bumped when sync brings in one of this capture's files, so the placeholders give way.
    @State private var arrivals = 0
    /// The field with the cursor in it.
    @State private var focus: Field?

    private enum Field { case note, transcript }

    var body: some View {
        Group {
            if embedded {
                fields.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    fields
                        .frame(maxWidth: 760, alignment: .leading)
                        .padding(28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .toolbar {
            if !embedded, let c = summary?.capture {
                ToolbarItemGroup {
                    Button { copyAll(c) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .help("Copy the date, note and transcript")
                    Button { model.setArchived(c.id, c.archivedAt == nil, undo: undoManager) } label: {
                        Label(c.archivedAt == nil ? "Archive" : "Unarchive",
                              systemImage: c.archivedAt == nil ? "archivebox" : "tray.and.arrow.up")
                    }
                    .help(c.archivedAt == nil ? "Archive" : "Unarchive")
                    Button { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                        .help("Delete everywhere")
                }
            }
        }
        .confirmationDialog("Delete this capture everywhere?", isPresented: $confirmDelete) {
            Button("Delete Everywhere", role: .destructive) { model.delete(captureID) }
        } message: {
            Text("It goes from this Mac, the hub and your other devices.")
        }
        .onChange(of: focus) { old, _ in if old != nil { model.kick() } } // done editing a field: send it
        .onDisappear { model.kick() }
        .task { await observe() }
        .onReceive(NotificationCenter.default.publisher(for: MediaStore.fileArrived)) { note in
            if (note.object as? String)?.hasPrefix(captureID + "/") == true { arrivals += 1 }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: embedded ? 16 : 22) {
            if let s = summary {
                if embedded { actions(s.capture) } else { header(s.capture) }
                if s.photoCount > 0 { photos(s) }
                if let audio = s.audio { audioSection(audio) }
                noteSection
                if s.capture.isTrack {
                    track(s.capture)
                } else if !embedded, let lat = s.capture.lat, let lon = s.capture.lon {
                    // Embedded, the day's map beside it already shows where.
                    location(lat, lon, s.capture.hAccuracy)
                }
            } else if loaded {
                Text("This capture is gone.").font(Theme.font(13)).foregroundStyle(Theme.muted)
            }
        }
    }

    /// The time and what the toolbar offers, for a capture opened inside a list.
    private func actions(_ c: Capture) -> some View {
        HStack(spacing: 14) {
            // The whole strip left of the buttons closes it, not just the digits.
            Button { close?() } label: {
                HStack(spacing: 14) {
                    Text(c.createdAt.clock).font(Theme.font(11, .bold)).tracking(0.7)
                    if c.archivedAt != nil { Text("· ARCHIVED").label() }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointerStyle(.link).help("Close")
            Group {
                Button("COPY") { copyAll(c) }.help("Copy the date, note and transcript")
                Button(c.archivedAt == nil ? "ARCHIVE" : "UNARCHIVE") { model.setArchived(c.id, c.archivedAt == nil, undo: undoManager) }
                Button("DELETE") { confirmDelete = true }.help("Delete everywhere")
            }
            .buttonStyle(.plain).pointerStyle(.link).font(Theme.font(10, .medium)).tracking(1.2)
        }
    }

    /// Why a file isn't on this Mac yet, for its placeholder.
    private func missingLabel(_ att: Attachment) -> String {
        if att.remoteKey == nil { return "Not uploaded yet" } // still on the device that made it
        if model.syncStatus.phase == .downloading(attachmentID: att.id) { return "Downloading…" }
        return model.syncStatus.lastError == nil ? "Waiting to download" : "Sync error"
    }

    private func header(_ c: Capture) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(c.createdAt.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                    .uppercased()).label()
                if c.archivedAt != nil { Text("· ARCHIVED").label() }
                if summary?.isLocalOnly == true { Text("· LOCAL ONLY").label() }
            }
            PageTitle(text: c.createdAt.clock)
        }
    }

    private func photos(_ s: CaptureSummary) -> some View {
        let _ = arrivals // re-check which files exist when one lands
        return AdaptiveGrid(minimum: 220, spacing: 12) {
            ForEach(s.attachments.filter { $0.kind == .photo }) { photo in
                VStack(alignment: .leading, spacing: 6) {
                    let url = MediaStore.url(for: photo.localPath)
                    if FileManager.default.fileExists(atPath: url.path) {
                        CopyablePhoto(path: photo.localPath)
                    } else {
                        Theme.surface.frame(height: 160).clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(Text(missingLabel(photo).uppercased()).label())
                    }
                    if let caption = photo.caption {
                        if embedded {
                            ClampedCaption(text: caption)
                        } else {
                            Text(caption).font(Theme.font(11)).lineSpacing(2).foregroundStyle(Theme.muted)
                                .textSelection(.enabled)
                        }
                    }
                    if model.describing.contains(photo.id) || model.library.inProgress.contains(photo.id) {
                        Text("DESCRIBING…").label()
                    } else if photo.caption != nil, let by = photo.captionModel {
                        Text(by.uppercased()).label().opacity(0.7)
                    }
                }
                .contextMenu {
                    if FileManager.default.fileExists(atPath: MediaStore.url(for: photo.localPath).path) {
                        Button("Copy as JPEG") { Task { await copyJPEG(photo.localPath) } }
                        if LocalModel.configured != nil {
                            Button(photo.caption == nil ? "Describe" : "Describe Again") { model.describe(photo.id) }
                        }
                    }
                    Button("Delete Photo", role: .destructive) { model.deletePhoto(photo.id) }
                }
            }
        }
    }

    @ViewBuilder private func audioSection(_ audio: Attachment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AUDIO").label()
            let _ = arrivals
            let url = MediaStore.url(for: audio.localPath)
            if FileManager.default.fileExists(atPath: url.path) {
                AudioPlayerRow(url: url, duration: audio.durationS ?? 0)
            } else {
                Text(missingLabel(audio)).font(Theme.font(12)).foregroundStyle(Theme.muted)
            }
            Text("TRANSCRIPT").label().padding(.top, 6)
            if summary?.capture.transcript == nil {
                Text("Not transcribed yet; the phone does that.").font(Theme.font(12)).foregroundStyle(Theme.muted)
            } else {
                editor($transcript, field: .transcript, placeholder: "Empty")
                    .onChange(of: transcript) { _, v in save { $0.transcript = v } }
            }
        }
    }

    private var noteSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("NOTE").label()
            editor($note, field: .note, placeholder: "Add a note…")
                .onChange(of: note) { _, v in save { $0.text = v.isEmpty ? nil : v } }
        }
    }

    private func editor(_ text: Binding<String>, field: Field, placeholder: String) -> some View {
        let db = model.db, id = captureID
        return ClampedEditor(
            text: text, placeholder: placeholder,
            noteNames: { typed in (try? db.writer.read { try AppDatabase.noteNames($0, matching: typed, excluding: id) }) ?? [] },
            openLink: { name in
                guard let found = try? db.writer.read({ try AppDatabase.note($0, named: name) }) else { return false }
                model.openSource = found
                return true
            },
            linkExists: { name in (try? db.writer.read { try AppDatabase.note($0, named: name) != nil }) ?? true },
            onFocus: { inside in
                if inside { focus = field } else if focus == field { focus = nil }
            })
    }

    /// A track's path and the logs made along it. The points come from the phone by way of the hub.
    private func track(_ c: Capture) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(c.trackSummary).font(Theme.font(10)).tracking(1.3)
                    .foregroundStyle(c.isRecordingTrack ? Theme.pink : Theme.muted)
                Spacer()
                if let end = c.endedAt {
                    Text("\(c.createdAt.clock) – \(end.clock)")
                        .font(Theme.font(11)).monospacedDigit().foregroundStyle(Theme.muted)
                }
            }
            TrackMap(track: c)
                .frame(height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private func location(_ lat: Double, _ lon: Double, _ accuracy: Double?) -> some View {
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("LOCATION").label()
                Spacer()
                Text(String(format: "%.5f, %.5f", lat, lon) + (accuracy.map { String(format: " · ±%.0f m", $0) } ?? ""))
                    .font(Theme.font(11)).monospacedDigit().foregroundStyle(Theme.muted).textSelection(.enabled)
                Button("OPEN IN MAPS") {
                    NSWorkspace.shared.open(URL(string: "maps://?ll=\(lat),\(lon)&q=Capture")!)
                }
                .buttonStyle(.plain).font(Theme.font(10, .medium)).tracking(1.2)
            }
            Map(initialPosition: .region(MKCoordinateRegion(center: coord, latitudinalMeters: 600, longitudinalMeters: 600))) {
                Marker("", coordinate: coord).tint(Theme.pink)
            }
            .frame(height: 200)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: Data

    private func observe() async {
        let id = captureID
        let observation = ValueObservation.tracking { db in
            try Capture.filter(key: id)
                .including(all: Capture.attachments.order(Attachment.Columns.createdAt))
                .asRequest(of: CaptureSummary.self)
                .fetchOne(db)
        }
        do {
            for try await s in observation.values(in: model.db.writer) {
                let first = !loaded
                summary = s.flatMap { $0.capture.deletion == .everywhere ? nil : $0 }
                // Take pulled edits, but never under the cursor.
                if first || focus != .note { note = s?.capture.text ?? "" }
                if first || focus != .transcript { transcript = s?.capture.transcript ?? "" }
                loaded = true
            }
        } catch {
            model.lastError = error.localizedDescription
        }
    }

    /// Writes only real changes, so opening a capture (or a pulled edit) doesn't dirty it.
    private func save(_ change: @escaping @Sendable (inout Capture) -> Void) {
        guard loaded, let before = summary?.capture else { return }
        var after = before
        change(&after)
        guard after.text != before.text || after.transcript != before.transcript else { return }
        model.edit(captureID, change)
    }

    private func copyAll(_ c: Capture) {
        var parts = [c.createdAt.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()) + " " + c.createdAt.clock]
        if let lat = c.lat, let lon = c.lon { parts.append(String(format: "%.6f, %.6f", lat, lon)) }
        if !note.isEmpty { parts.append(note) }
        if !transcript.isEmpty { parts.append(transcript) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(parts.joined(separator: "\n\n"), forType: .string)
    }
}

/// Puts the photo on the clipboard as a JPEG, converting it if it's stored as something else.
@MainActor @discardableResult
private func copyJPEG(_ path: String) async -> Bool {
    let url = MediaStore.url(for: path)
    guard let jpeg = await Task.detached(operation: { ImageFile.asJPEG(at: url) }).value else { return false }
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setData(jpeg, forType: NSPasteboard.PasteboardType("public.jpeg"))
}

/// A capture's photo with a copy button that shows while the pointer is over it.
private struct CopyablePhoto: View {
    let path: String
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        CapturePhoto(path: path)
            .onTapGesture(count: 2) { NSWorkspace.shared.open(MediaStore.url(for: path)) }
            .help("Double-click to open")
            .overlay(alignment: .topTrailing) {
                if hovering || copied {
                    Button {
                        Task {
                            guard await copyJPEG(path) else { return }
                            copied = true
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        Text(copied ? "COPIED" : "COPY AS JPEG")
                            .font(Theme.font(10, .medium)).tracking(1.2)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
            }
            .onHover { hovering = $0 }
    }
}

/// A photo's caption held to two lines, with a button for the rest when there is more.
private struct ClampedCaption: View {
    let text: String
    @State private var expanded = false
    @State private var full: CGFloat = 0
    @State private var clamped: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            caption.lineLimit(expanded ? nil : 2)
                .textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !expanded { clamped = $0 } }
                // Same text, same width, never drawn: how tall it would be unclamped.
                .background {
                    caption.fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { full = $0 }
                        .hidden()
                }
            if expanded || full > clamped + 1 {
                Button(expanded ? "LESS ↑" : "MORE ↓") { expanded.toggle() }
                    .buttonStyle(.plain).pointerStyle(.link).font(Theme.font(10, .medium)).tracking(1.2)
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private var caption: some View {
        Text(text).font(Theme.font(11)).lineSpacing(2).foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A text editor that shows six lines and scrolls inside itself past that. When there's
/// more than fits, the scroll bar stays visible and a button under it opens the whole text.
private struct ClampedEditor: View {
    @Binding var text: String
    let placeholder: String
    let noteNames: (String) -> [String]
    let openLink: (String) -> Bool
    let linkExists: (String) -> Bool
    let onFocus: (Bool) -> Void
    @State private var textHeight: CGFloat = 0
    private let sixLines = 6 * LinkedTextEditor.lineHeight
    @State private var expanded = false

    private var overflows: Bool { textHeight > sixLines + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LinkedTextEditor(text: $text, noteNames: noteNames, openLink: openLink, linkExists: linkExists,
                             onHeight: { textHeight = $0 }, onFocus: onFocus)
                .frame(height: expanded ? max(textHeight, 60) : min(max(textHeight, 60), sixLines))
                .padding(10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder).font(Theme.font(14)).foregroundStyle(Theme.muted)
                            .padding(.horizontal, 15).padding(.vertical, 10).allowsHitTesting(false)
                    }
                }
            if overflows {
                Button(expanded ? "SHOW LESS ↑" : "SHOW ALL ↓") { expanded.toggle() }
                    .buttonStyle(.plain).font(Theme.font(10, .medium)).tracking(1.2)
                    .foregroundStyle(Theme.muted)
            }
        }
    }
}

/// As many equal columns as fit, each row as tall as its tallest cell. Not lazy, on purpose:
/// LazyVGrid keeps the height it measured before the photos loaded, so once they grow the
/// last row runs under whatever comes after the grid.
private struct AdaptiveGrid: Layout {
    var minimum: CGFloat
    var spacing: CGFloat

    private struct Grid {
        var columns: Int
        var cellWidth: CGFloat
        var rowHeights: [CGFloat]
    }

    private func grid(width: CGFloat, _ subviews: Subviews) -> Grid {
        let columns = max(1, Int((width + spacing) / (minimum + spacing)))
        let cellWidth = max(0, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        let rows = stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: cellWidth, height: nil)).height }
                .max() ?? 0
        }
        return Grid(columns: columns, cellWidth: cellWidth, rowHeights: rows)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width ?? .infinity
        let width = proposed.isFinite ? proposed : minimum * 3 + spacing * 2
        let g = grid(width: width, subviews)
        let height = g.rowHeights.reduce(0, +) + spacing * CGFloat(max(0, g.rowHeights.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let g = grid(width: bounds.width, subviews)
        var y = bounds.minY
        for (row, height) in g.rowHeights.enumerated() {
            for column in 0..<g.columns {
                let i = row * g.columns + column
                guard i < subviews.count else { break }
                subviews[i].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (g.cellWidth + spacing), y: y),
                    anchor: .topLeading, proposal: ProposedViewSize(width: g.cellWidth, height: nil))
            }
            y += height + spacing
        }
    }
}
