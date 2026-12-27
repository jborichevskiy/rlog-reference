import GRDB
import PhotosUI
import SwiftUI

/// Full-screen capture: recording controls, photos, text. Stop ends audio but keeps
/// the capture open; Done (or swiping away) marks it done and queues sync.
/// Everything you touch while recording sits in the bottom half for one-handed use.
/// With audio, the top is the transcript: live while recording, then the saved one.
struct CaptureView: View {
    let captureID: String
    @Environment(AppModel.self) private var model

    @State private var text = ""
    @State private var photos: [Attachment] = []
    @State private var audio: Attachment?
    @State private var transcript: String?
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var confirmCancel = false
    @FocusState private var textFocused: Bool

    var body: some View {
        VStack(spacing: 18) {
            StatusHeader()
            let showsTranscript = audio != nil || model.recorder.isRecording
            Group {
                if showsTranscript { transcriptSection } else { recordingSection }
            }
            // minHeight 0: this section absorbs any squeeze, so NOTE and the buttons always fit.
            .frame(minHeight: 0, maxHeight: .infinity)
            .clipped()
            // The transcript sits close to NOTE. Outside the clip, or the bottom of the
            // audio row (DELETE's border) gets cut off.
            .padding(.bottom, showsTranscript ? -10 : 0)
            .contentShape(Rectangle())
            .onTapGesture { textFocused = false }
            noteSection
            photoSection
            actionRow
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .confirmationDialog("Discard this capture?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { model.cancelCapture() }
        } message: {
            Text("The recording, note and photos will be deleted.")
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { model.addPhoto($0, fromCamera: true) }.ignoresSafeArea()
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            pickerItems = []
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        model.addPhoto(image)
                    }
                }
            }
        }
        .onChange(of: text) { _, value in model.setText(value) }
        .onChange(of: textFocused) { _, focused in if focused { model.stopRecording() } }
        .task(id: captureID) {
            if let c = try? await model.db.writer.read({ try Capture.fetchOne($0, key: captureID) }) {
                text = c.text ?? ""
            }
            // Started from TYPE, PASTE or SNAP: go straight to the keyboard or the camera.
            switch model.pendingFocus {
            case .note:
                textFocused = true
            case .camera where UIImagePickerController.isSourceTypeAvailable(.camera):
                // Presenting over a cover that is still animating in gets dropped.
                try? await Task.sleep(for: .milliseconds(450))
                showCamera = true
            default:
                break
            }
            model.pendingFocus = nil
            let id = captureID
            let observation = ValueObservation.tracking { db in
                (try Attachment.filter(Attachment.Columns.captureId == id)
                    .order(Attachment.Columns.createdAt).fetchAll(db),
                 try String.fetchOne(db, sql: "SELECT transcript FROM captures WHERE id = ?", arguments: [id]))
            }
            do {
                for try await (atts, saved) in observation.values(in: model.db.writer) {
                    photos = atts.filter { $0.kind == .photo }
                    audio = atts.first { $0.kind == .audio }
                    transcript = saved
                }
            } catch {}
        }
    }

    /// More than a throwaway: over 5 s of audio, over 5 characters, or any photo.
    private var hasSubstance: Bool {
        (audio?.durationS ?? 0) > 5
            || text.trimmingCharacters(in: .whitespacesAndNewlines).count > 5
            || !photos.isEmpty
    }

    // MARK: Sections

    /// Newest words at the bottom, full strength; older lines fade out toward the top.
    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            FadingTail { transcriptText }
            audioRow
        }
    }

    /// The saved transcript once there is one, else what the live preview heard.
    @ViewBuilder private var transcriptText: some View {
        let recording = model.recorder.isRecording
        let heard = recording ? model.recorder.live.text : (transcript ?? model.recorder.live.text)
        if !heard.isEmpty {
            Text(heard)
                .font(Theme.font(20, .light))
                .lineSpacing(9)
                .tracking(-0.2)
        } else {
            Text(recording ? "Listening…" : transcript == nil ? "Transcribing…" : "No speech found.")
                .font(Theme.font(14)).italic().foregroundStyle(Theme.muted)
        }
    }

    /// Timer and meter while recording; length and DELETE once stopped.
    @ViewBuilder private var audioRow: some View {
        let recorder = model.recorder
        HStack(spacing: 12) {
            if recorder.isRecording {
                Circle().fill(Theme.pink).frame(width: 8, height: 8)
            } else {
                PixelIcon.check
            }
            Text(Duration.seconds(recorder.isRecording ? recorder.elapsed : (audio?.durationS ?? 0))
                .formatted(.time(pattern: .minuteSecond)))
                .font(Theme.font(34, .light))
                .tracking(-1)
                .monospacedDigit()
            Spacer(minLength: 0)
            if recorder.isRecording {
                SegmentedMeter(level: recorder.level, size: 9)
            } else {
                Button { model.discardAudio() } label: {
                    Text("DELETE")
                        .font(Theme.font(10, .medium)).tracking(1.1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fg.opacity(0.5), lineWidth: 1))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Delete audio")
            }
        }
    }

    /// No audio: a muted 0:00 and why.
    private var recordingSection: some View {
        VStack(spacing: 20) {
            Text(Duration.seconds(0).formatted(.time(pattern: .minuteSecond)))
                .font(Theme.font(56, .light))
                .tracking(-2)
                .monospacedDigit()
                .foregroundStyle(Theme.muted)
            SegmentedMeter(level: 0)
            Text(model.recorder.onCall ? "NO AUDIO · ON A CALL" : "NO AUDIO")
                .font(Theme.font(11))
                .tracking(1.3)
        }
    }

    private var noteSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("NOTE").label()
            TextField("Type or paste…", text: $text, axis: .vertical)
                .font(Theme.font(14))
                .lineLimit(3...8)
                .focused($textFocused)
                .padding(12)
                .frame(minHeight: 76, alignment: .topLeading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg.opacity(0.3), lineWidth: 1.5))
        }
    }

    /// There's a question to send: audio (recording or stopped) or a note, and an agent to ask.
    private var canAsk: Bool {
        AgentClient.configured != nil
            && (audio != nil || model.recorder.isRecording
                || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var photoSection: some View {
        let offersAudio = audio == nil && !model.recorder.isRecording && !model.recorder.onCall
        // Four tiles only fit beside a thumbnail if they're narrower.
        let tile: CGFloat = canAsk && offersAudio ? 66 : 76
        return HStack(spacing: 8) {
            // ASK sits on the left, away from the tools that add to the capture: it sends
            // what was said and the note to the agent instead of saving them.
            if canAsk {
                Button { textFocused = false; Task { await model.askFromCapture() } } label: {
                    ToolTile(title: model.asking ? "…" : "ASK", width: tile) { PixelIcon.question }
                }
                .buttonStyle(OutlineButtonStyle(radius: 10))
                .disabled(model.asking)
                .accessibilityLabel("Ask the agent")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(photos) { Thumbnail(path: $0.localPath) }
                }
            }
            .defaultScrollAnchor(.trailing)
            .frame(maxWidth: .infinity)

            // One audio per capture: offered when there's none (deleted, or started from +).
            if offersAudio {
                Button { Task { await model.startCapture(withAudio: true) } } label: {
                    ToolTile(title: "AUDIO", width: tile) { PixelIcon.waveform.frame(width: 20) }
                }
                .buttonStyle(OutlineButtonStyle(radius: 10))
                .accessibilityLabel("Record audio")
            }

            // Reaching for a photo or the keyboard means the talking is over.
            Button { model.stopRecording(); showCamera = true } label: {
                ToolTile(title: "CAMERA", width: tile) { PixelIcon.camera }
            }
            .buttonStyle(OutlineButtonStyle(radius: 10))
            .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
            .accessibilityLabel("Take photo")

            Button { model.stopRecording(); showLibrary = true } label: {
                ToolTile(title: "LIBRARY", width: tile) { PixelIcon.photo.frame(width: 20) }
            }
            .buttonStyle(OutlineButtonStyle(radius: 10))
            .photosPicker(isPresented: $showLibrary, selection: $pickerItems, maxSelectionCount: 20, matching: .images)
            .accessibilityLabel("Pick from library")
        }
        .frame(height: 64)
    }

    /// STOP (then CANCEL) on the left, DONE bottom-right under the thumb.
    @ViewBuilder private var actionRow: some View {
        let recorder = model.recorder
        HStack(spacing: 10) {
            if recorder.isRecording {
                Button { model.stopRecording() } label: {
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 2).fill(Theme.ink).frame(width: 14, height: 14)
                        Text("STOP")
                    }
                }
                .buttonStyle(ChunkyButtonStyle(fill: Theme.pink, text: Theme.ink))
            } else {
                // After STOP the same spot becomes CANCEL: one tap discards a throwaway,
                // anything substantial asks first.
                Button {
                    if hasSubstance { confirmCancel = true } else { model.cancelCapture() }
                } label: {
                    Text("CANCEL")
                        .font(Theme.font(16, .bold))
                        .tracking(1.6)
                        .frame(maxWidth: .infinity, minHeight: 68)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OutlineButtonStyle(radius: 14))
            }
            Button("DONE") { model.finishCapture() }
                .buttonStyle(ChunkyButtonStyle())
        }
    }
}

private struct ToolTile<Icon: View>: View {
    let title: String
    var width: CGFloat = 76
    @ViewBuilder let icon: Icon

    var body: some View {
        VStack(spacing: 6) {
            icon
            Text(title).font(Theme.font(10)).tracking(1)
        }
        .frame(width: width, height: 64)
    }
}

private struct Thumbnail: View {
    let path: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Theme.surface
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: path) {
            let url = MediaStore.url(for: path)
            image = await Task.detached {
                UIImage(contentsOfFile: url.path)?.preparingThumbnail(of: CGSize(width: 192, height: 192))
            }.value
        }
    }
}
