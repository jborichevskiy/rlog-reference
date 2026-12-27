import SwiftUI

/// A full-screen web page that an agent on the Mac mini rewrites when asked.
/// - Tap with three fingers for the conversation, which is itself a page of the site (ChatPage).
/// - Shake the phone for the app's own panel: history, stop, and a reset for the chat page.
/// - That tap is the app's only gesture on a page; every other touch is the page's.
/// - "POINT" in the conversation closes it, and the next tap on the page picks what to talk about.
/// - "×3" in the conversation asks for three takes; a bar over the page switches between them.
@main
struct PlaygroundApp: App {
    @State private var shell = Shell()
    @State private var builder = Builder()
    /// Picking something on the page to talk about: the next tap chooses it.
    @State private var picking = false
    @State private var picked: Pointing?
    @State private var chat = ChatPage()
    @State private var chatting = false
    @State private var repairing = false

    var body: some Scene {
        WindowGroup {
            ZStack {
                Look.paper.ignoresSafeArea()
                    .sheet(isPresented: $repairing) {
                        Panel(builder: builder, shell: shell, chat: chat)
                            .presentationDetents([.medium, .large])
                            .presentationBackground(Look.paper)
                    }
                WebView(shell: shell).ignoresSafeArea()
                if let problem = shell.problem {
                    VStack(spacing: 18) {
                        Text(problem).font(Look.font(13)).multilineTextAlignment(.center)
                        Button { shell.reload() } label: { Text("TRY AGAIN").font(Look.font(12, .medium)).tracking(1) }
                        Button { chatting = true } label: { Text("OPEN CHAT").font(Look.font(12, .medium)).tracking(1) }
                    }
                    .foregroundStyle(Look.ink).padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.paper)
                }
                pointer.ignoresSafeArea().allowsHitTesting(false)
                if picking { picker.ignoresSafeArea() }
            }
            .overlay(alignment: .bottom) {
                if let takes = builder.takes, !picking { TakesBar(builder: builder, takes: takes).padding(.bottom, 8) }
            }
            .sheet(isPresented: $chatting) {
                ChatSheet(chat: chat, builder: builder, panel: openPanel)
                    .presentationDetents([.medium, .large])
                    // A drag inside the chat scrolls it; the grabber resizes the sheet.
                    .presentationContentInteraction(.scrolls)
                    .presentationBackground(Look.paper)
            }
            .onReceive(NotificationCenter.default.publisher(for: .shaken)) { _ in openPanel() }
            .task {
                shell.summon = { if !repairing { chatting = true } }
                chat.attach(builder: builder, shell: shell) { chatting = false }
                chat.point = { chatting = false; picked = nil; picking = true }
                shell.ask = { text, fresh in
                    guard builder.takes == nil else { throw Native.Failure(errorDescription: "Keep or drop the three takes first.") }
                    guard !(fresh && builder.working) else { throw Native.Failure(errorDescription: "The builder is still working on the current thread.") }
                    if fresh { builder.startOver() }
                    Task { await builder.send(text) }
                }
                builder.changed = { shell.reload(); chat.reload() }
                builder.snapshot = { await shell.snapshot() }
                builder.pageErrors = { shell.errors }
                builder.show = { name in Task { await shell.setTake(name) } }
                if UserDefaults.standard.bool(forKey: "PlayOpenChat") { chatting = true }
                if UserDefaults.standard.bool(forKey: "PlayOpenPanel") { repairing = true }
                await shell.start()
                await builder.refresh()
                if !Config.skipPermissions {
                    await Permissions.requestAll()
                    await Dictation.prepare()
                }
            }
        }
    }

    /// The app's own panel takes the chat's place: one sheet at a time.
    private func openPanel() {
        guard !repairing else { return }
        guard chatting else { repairing = true; return }
        chatting = false
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            repairing = true
        }
    }

    /// A frame around what was picked, and what the builder is doing while it works.
    @ViewBuilder private var pointer: some View {
        ZStack(alignment: .topLeading) {
            if let rect = picked?.rect {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Look.pink, lineWidth: 2)
                    .frame(width: max(rect.width, 12), height: max(rect.height, 12))
                    .offset(x: rect.minX, y: rect.minY)
            }
            if picking || builder.working {
                Text(picking ? "Tap what you mean" : builder.activity.isEmpty ? "Working…" : "Working: \(builder.activity)")
                    .font(Look.font(14)).foregroundStyle(Look.paper).lineLimit(4)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Look.ink.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.horizontal, 20).padding(.bottom, 50)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Takes the next tap instead of the page: what is under it goes to the chat, which reopens.
    private var picker: some View {
        Color.black.opacity(0.001)
            .gesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
                Task {
                    let found = await shell.element(at: tap.location)
                    picked = found
                    builder.pointing = found
                    try? await Task.sleep(for: .milliseconds(450))
                    picking = false
                    picked = nil
                    chatting = true
                }
            })
    }
}

/// Over the page while three takes are open: look at A, B or C, keep the one on screen, or drop all.
struct TakesBar: View {
    let builder: Builder
    let takes: TakeSet

    var body: some View {
        HStack(spacing: 6) {
            ForEach(takes.takes) { take in
                Button { builder.look(take.name) } label: {
                    Text(take.state == "working" ? "\(take.name.uppercased())…" : take.name.uppercased())
                        .font(Look.font(15, .medium))
                        .foregroundStyle(builder.showing == take.name ? Look.ink : Look.paper)
                        .frame(width: 46, height: 40)
                        .background(builder.showing == take.name ? Look.paper : Look.paper.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                }
            }
            Button { Task { await builder.keep() } } label: {
                Text("KEEP").font(Look.font(12, .medium)).tracking(1).foregroundStyle(Look.paper)
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(Look.teal.opacity(builder.showing == nil ? 0.35 : 1), in: RoundedRectangle(cornerRadius: 9))
            }
            .disabled(builder.showing == nil)
            Button { Task { await builder.drop() } } label: {
                Text("DROP").font(Look.font(12, .medium)).tracking(1).foregroundStyle(Look.paper.opacity(0.7))
                    .padding(.horizontal, 10).frame(height: 40)
            }
        }
        .padding(6)
        .background(Look.ink.opacity(0.94), in: RoundedRectangle(cornerRadius: 14))
    }
}
