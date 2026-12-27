import SwiftUI

/// The hub, the agent, and photo captions. Defaults come from Config/Local.xcconfig,
/// as on the phone; anything typed here overrides them.
struct MacSettingsView: View {
    @Environment(MacModel.self) private var model
    @State private var serverURL = SyncSettings.serverURLString
    @State private var token = SyncSettings.token
    @State private var agentURL = SyncSettings.agentURLString
    @State private var agentToken = SyncSettings.agentToken
    @State private var localURL = LocalModelSettings.urlString
    @State private var localModel = LocalModelSettings.model
    @State private var localPrompt = LocalModelSettings.prompt
    @State private var localFormat = LocalModelSettings.format
    @State private var localThinking = LocalModelSettings.thinking

    var body: some View {
        Form {
            Section("Hub") {
                TextField("Server URL", text: $serverURL, prompt: Text("http://mini.tailnet.ts.net:8788"))
                SecureField("Token", text: $token)
                LabeledContent("This Mac", value: SyncSettings.deviceID)
                LabeledContent("Status") { SyncButton(sync: model.sync, status: model.syncStatus) }
                if let error = model.syncStatus.lastError {
                    Text(error).font(.caption).foregroundStyle(Theme.pink).textSelection(.enabled)
                }
            }
            Section("Agent (Ask)") {
                TextField("Agent URL", text: $agentURL, prompt: Text("http://mini.tailnet.ts.net:8790"))
                SecureField("Agent token", text: $agentToken)
            }
            Section {
                TextField("Ollama URL", text: $localURL, prompt: Text(LocalModelSettings.defaultURL))
                TextField("Model", text: $localModel, prompt: Text(LocalModelSettings.defaultModel))
                LabeledContent("Prompt") {
                    TextEditor(text: $localPrompt)
                        .font(.system(size: 12))
                        .frame(height: 96)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }
                Button("Use the Default Prompt") { localPrompt = LocalModelSettings.defaultPrompt }
                    .disabled(localPrompt == LocalModelSettings.defaultPrompt)
                Toggle("Think before answering", isOn: $localThinking)
                TextField("Format without thinking", text: $localFormat, prompt: Text("Empty: the model always thinks"))
                    .help("The whole prompt in the model's own tokens, with {image} and {prompt}. Inkling needs it to skip thinking.")
            } header: {
                Text("Photo captions (local model in Ollama)")
            } footer: {
                Text("Works through every photo without a caption when started from the sidebar, and describes any photo on request. Thinking is slower and reads text more carefully; the format is how Inkling is asked to skip it.")
            }
            HStack {
                Spacer()
                Button("Save and Sync") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        // The prompt can also be edited in the library photos view.
        .onAppear {
            localPrompt = LocalModelSettings.prompt
            localThinking = LocalModelSettings.thinking
        }
        .frame(width: 520)
        .padding(.vertical, 8)
    }

    private func save() {
        SyncSettings.serverURLString = serverURL
        SyncSettings.token = token
        SyncSettings.agentURLString = agentURL
        SyncSettings.agentToken = agentToken
        LocalModelSettings.urlString = localURL
        LocalModelSettings.model = localModel
        LocalModelSettings.prompt = localPrompt
        LocalModelSettings.format = localFormat
        LocalModelSettings.thinking = localThinking
        model.kick()
    }
}
