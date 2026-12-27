import AppIntents

/// Action Button entry point: opens the app and starts recording immediately.
/// Pressing again while recording stops the recording (the capture stays open).
struct NewCaptureIntent: AppIntent {
    static let title: LocalizedStringResource = "New Capture"
    static let description = IntentDescription("Start a voice capture.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = AppModel.shared
        if model.recorder.isRecording {
            model.stopRecording()
        } else {
            await model.startCapture(withAudio: true)
        }
        return .result()
    }
}

struct RlogShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NewCaptureIntent(),
            phrases: ["New \(.applicationName)", "Start \(.applicationName)"],
            shortTitle: "New Capture",
            systemImageName: "mic.circle.fill")
        AppShortcut(
            intent: OpenTodayNoteIntent(),
            phrases: ["Open today's note in \(.applicationName)"],
            shortTitle: "Today's Note",
            systemImageName: "calendar")
    }
}
