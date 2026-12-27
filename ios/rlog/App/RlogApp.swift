import SwiftUI

@main
struct RlogApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Diagnostics.install()
        AppModel.shared.launch()
    }

    var body: some Scene {
        WindowGroup {
            HomeView().appColumn()
                .environment(model)
                .fullScreenCover(isPresented: Binding(
                    get: { model.activeCaptureID != nil },
                    set: { if !$0 { model.finishCapture() } }
                )) {
                    if let id = model.activeCaptureID {
                        CaptureView(captureID: id).appColumn().environment(model)
                    }
                }
                .onOpenURL { model.open($0) }
                .task {
                    // Periodic sync while foregrounded.
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(60))
                        if scenePhase == .active { await model.sync.kick() }
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            Log.event("app", "scene \(phase)")
            Diagnostics.inFront(phase != .background)
            if phase != .active { model.reloadWidgets() }
            guard phase == .active else { return }
            Task {
                await model.importShares()
                await model.sync.kick(force: true)
                await model.importLibrary()
            }
        }
    }
}

private extension View {
    func appColumn() -> some View {
        // The editor uses 18 pt gutters on both sides of its 720 pt writing area.
        frame(maxWidth: 720 + 2 * 18)
            .frame(maxWidth: .infinity)
            .background(Theme.bg.ignoresSafeArea())
    }
}
