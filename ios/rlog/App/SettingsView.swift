import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    @State private var serverURL = SyncSettings.serverURLString
    @State private var token = SyncSettings.token
    @State private var testResult: String?
    @State private var testOK = false
    @State private var testing = false
    @State private var agentURL = SyncSettings.agentURLString
    @State private var agentToken = SyncSettings.agentToken
    @State private var agentResult: String?
    @State private var agentOK = false
    @State private var agentTesting = false
    @State private var saveCameraPhotos = SaveToPhotos.enabled
    @State private var libraryImport = LibraryImportSettings.enabled
    @State private var libraryScreenshots = LibraryImportSettings.includeScreenshots
    @State private var libraryWiFiOnly = LibraryImportSettings.wifiOnly
    @State private var libraryNote: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                BackLink()
                PageTitle(text: "Settings")
                serverSection
                agentSection
                photoSection
                cameraSection
                librarySection
                breadcrumbSection
                syncSection
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onDisappear {
            save()
            Task { await model.sync.kick(force: true) }
        }
    }

    // MARK: Sections

    private var serverSection: some View {
        section("SERVER") {
            if testing {
                ProgressView().controlSize(.small)
            } else if testResult != nil {
                tag(testOK ? "CONNECTED" : "FAILED", fill: testOK ? Theme.solid : Theme.pink,
                    text: testOK ? Theme.onSolid : Theme.ink)
            }
        } content: {
            field("URL", text: $serverURL, placeholder: "https://…")
                .keyboardType(.URL)
            VStack(alignment: .leading, spacing: 6) {
                Text("TOKEN · KEYCHAIN").label()
                SecureField("Token", text: $token)
                    .modifier(FieldStyle())
            }
            if let testResult, !testOK {
                Text(testResult).font(Theme.font(11)).foregroundStyle(Theme.muted)
            }
            HStack(spacing: 8) {
                smallButton("TEST") {
                    save()
                    Task { await test() }
                }
                smallButton("OPEN INBOX ↗") {
                    save()
                    if let url = SyncSettings.inboxLoginURL { openURL(url) }
                }
                .disabled(serverURL.isEmpty || token.isEmpty)
            }
        }
    }

    private var agentSection: some View {
        section("AGENT · MAC MINI") {
            if agentTesting {
                ProgressView().controlSize(.small)
            } else if agentResult != nil {
                tag(agentOK ? "CONNECTED" : "FAILED", fill: agentOK ? Theme.solid : Theme.pink,
                    text: agentOK ? Theme.onSolid : Theme.ink)
            }
        } content: {
            field("URL", text: $agentURL, placeholder: "http://mac-mini.tailnet.ts.net:8787")
                .keyboardType(.URL)
            VStack(alignment: .leading, spacing: 6) {
                Text("TOKEN · KEYCHAIN").label()
                SecureField("PI_SERVER_TOKEN", text: $agentToken)
                    .modifier(FieldStyle())
            }
            if let agentResult, !agentOK {
                Text(agentResult).font(Theme.font(11)).foregroundStyle(Theme.muted)
            }
            smallButton("TEST") {
                save()
                Task { await testAgent() }
            }
            .disabled(agentURL.isEmpty)
            Text("Search shows ASK when this is set: the agent reads every log and photo caption, and answers with links back to them.")
                .font(Theme.font(11)).lineSpacing(3).foregroundStyle(Theme.muted)
        }
    }

    private var photoSection: some View {
        section("PHOTO CAPTIONS") {
            let waiting = model.syncStatus.undescribed
            Text(waiting == 0 ? "ALL CAPTIONED" : "\(waiting) WAITING FOR THE MAC").label()
        } content: {
            Text("New photos wait for the Mac to describe them with its local model, and the caption syncs back so search can find the photo by what's in it.")
                .font(Theme.font(11)).lineSpacing(3).foregroundStyle(Theme.muted)
        }
    }

    private var cameraSection: some View {
        section("CAMERA") {
            EmptyView()
        } content: {
            Button {
                saveCameraPhotos.toggle()
                SaveToPhotos.enabled = saveCameraPhotos
            } label: {
                HStack(spacing: 12) {
                    Checkbox(on: saveCameraPhotos)
                    Text("Save photos to the camera roll").font(Theme.font(14))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text("Photos taken with rlog's camera also go to Photos. Ones picked from your library are already there.")
                .font(Theme.font(11)).lineSpacing(3).foregroundStyle(Theme.muted)
        }
    }

    private var librarySection: some View {
        section("PHOTO LIBRARY") {
            EmptyView()
        } content: {
            toggle("Bring in new photos", on: libraryImport) {
                let turnOn = !libraryImport
                Task {
                    libraryImport = await model.setLibraryImport(turnOn)
                    libraryNote = turnOn && !libraryImport
                        ? "rlog needs Full Access to Photos: iOS Settings → Apps → rlog → Photos." : nil
                    if libraryImport { await model.importLibrary() }
                }
            }
            if libraryImport {
                toggle("Include screenshots", on: libraryScreenshots) {
                    libraryScreenshots.toggle()
                    LibraryImportSettings.includeScreenshots = libraryScreenshots
                }
                toggle("Upload them on Wi-Fi only", on: libraryWiFiOnly) {
                    libraryWiFiOnly.toggle()
                    LibraryImportSettings.wifiOnly = libraryWiFiOnly
                }
            }
            if let libraryNote {
                Text(libraryNote).font(Theme.font(11)).lineSpacing(3).foregroundStyle(Theme.pink)
            }
            Text("Photos added to your library from now on come into rlog as originals, grouped when taken within \(Int(PhotoLibraryImporter.gap / 60)) minutes of each other. Like every photo, they wait for the Mac to describe them. Deleting one here leaves it in Photos.")
                .font(Theme.font(11)).lineSpacing(3).foregroundStyle(Theme.muted)
        }
    }

    private func toggle(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Checkbox(on: on)
                Text(title).font(Theme.font(14))
                Spacer()
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var breadcrumbSection: some View {
        section("BREADCRUMBS") {
            Button {
                model.tracker.enabled.toggle()
            } label: {
                HStack(spacing: 12) {
                    Checkbox(on: model.tracker.enabled)
                    Text("Track location").font(Theme.font(14))
                    Spacer()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(model.tracker.enabled ? .isSelected : [])
            HStack(spacing: 8) {
                stat("LAST POINT") {
                    if let last = model.tracker.lastKept {
                        Text(last.timestamp, style: .relative) + Text(" ago")
                    } else {
                        Text("—")
                    }
                }
                stat("THIS SESSION") { Text("\(model.tracker.keptCount) pts") }
            }
            if let diag = model.tracker.diagnostic {
                Text(diag).font(Theme.font(11)).foregroundStyle(Theme.pink)
            }
            Text("A point every \(Int(LocationTracker.minDistance)) m or \(Int(LocationTracker.minInterval)) s. Needs “Always” location access.")
                .font(Theme.font(11)).lineSpacing(3).foregroundStyle(Theme.muted)
        }
    }

    private var syncSection: some View {
        section("SYNC") {
            if let last = model.syncStatus.lastSuccess {
                (Text("last ") + Text(last, style: .relative) + Text(" ago"))
                    .font(Theme.font(11)).foregroundStyle(Theme.muted)
            }
        } content: {
            if let err = model.syncStatus.lastError {
                Text(err).font(Theme.font(11)).foregroundStyle(Theme.pink)
            }
            HStack(spacing: 12) {
                SyncButton(sync: model.sync, status: model.syncStatus)
                Spacer()
                Button("SYNC NOW") {
                    save()
                    Task { await model.sync.kick(force: true) }
                }
                .buttonStyle(ChunkyButtonStyle(height: 44, fontSize: 11))
                .frame(width: 140)
            }
        }
    }

    // MARK: Building blocks

    private func section(_ title: String, @ViewBuilder trailing: () -> some View = { EmptyView() },
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(Theme.fg.opacity(0.3)).frame(height: 1)
            HStack {
                Text(title).font(Theme.font(11, .medium)).tracking(1.5)
                Spacer()
                trailing()
            }
            content()
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).label()
            TextField(placeholder, text: text)
                .modifier(FieldStyle())
        }
    }

    private func smallButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.font(11, .medium)).tracking(0.9)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(OutlineButtonStyle(radius: 8))
    }

    private func stat(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).label()
            value().font(Theme.font(15, .medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Theme.fg.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
    }

    private func tag(_ text: String, fill: Color, text color: Color) -> some View {
        Text(text)
            .font(Theme.font(10, .bold)).tracking(1.2)
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(fill, in: RoundedRectangle(cornerRadius: 5))
    }

    // MARK: Actions

    private func save() {
        SyncSettings.serverURLString = serverURL
        SyncSettings.token = token
        SyncSettings.agentURLString = agentURL
        SyncSettings.agentToken = agentToken
    }

    private func test() async {
        guard let base = SyncSettings.serverURL else {
            testOK = false
            testResult = "Invalid URL"
            return
        }
        testing = true
        defer { testing = false }
        do {
            try await APIClient(baseURL: base, token: SyncSettings.token).health()
            testOK = true
            testResult = "Connected and authorized"
        } catch {
            testOK = false
            testResult = error.localizedDescription
        }
    }

    private func testAgent() async {
        guard let client = AgentClient.configured else {
            agentOK = false
            agentResult = "Invalid URL"
            return
        }
        agentTesting = true
        defer { agentTesting = false }
        do {
            try await client.check()
            agentOK = true
            agentResult = "Connected and authorized"
        } catch {
            agentOK = false
            agentResult = error.localizedDescription
        }
    }
}

private struct FieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.font(13))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.fg.opacity(0.3), lineWidth: 1.5))
    }
}

private struct Checkbox: View {
    let on: Bool
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(on ? Theme.solid : .clear)
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(Theme.fg, lineWidth: 1.5)
            if on { PixelIcon.check.foregroundStyle(Theme.onSolid) }
        }
        .frame(width: 20, height: 20)
    }
}
