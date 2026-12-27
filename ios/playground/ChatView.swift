import SwiftUI

nonisolated enum Look {
    // The site's colours (style.css), light and dark, so the app's own surfaces match the pages.
    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        func ui(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(UIColor { $0.userInterfaceStyle == .dark ? ui(dark) : ui(light) })
    }
    static let paper = pair(0xE8E1D3, 0x161212)
    static let ink = pair(0x161212, 0xE8E1D3)
    static let muted = pair(0x5A514C, 0xA39A8F)
    static let pink = Color(red: 0.89, green: 0.27, blue: 0.42)
    static let teal = Color(red: 0.24, green: 0.62, blue: 0.55)
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

/// The app's own panel, behind a shake: it is not part of the site, so it works whatever state
/// the site is in. It can stop the builder, step back through the site's history, and put the
/// chat page back as it shipped. The conversation itself is a page of the site (ChatPage).
struct Panel: View {
    let builder: Builder
    let shell: Shell
    let chat: ChatPage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Text("PLAYGROUND").font(Look.font(12, .medium)).tracking(1.2)
                Spacer()
                button("HOME") { shell.home(); dismiss() }
                button("RELOAD") { shell.reload(); dismiss() }
            }
            .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 14)

            if let problem = builder.problem {
                Text(problem).font(Look.font(12)).foregroundStyle(Look.pink)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.bottom, 10)
            }
            HStack(spacing: 10) {
                action("RESET THE CHAT PAGE", Look.ink) { Task { await builder.resetChat(); chat.reload() } }
                if builder.working { action("STOP", Look.pink) { Task { await builder.stop() } } }
                Spacer()
            }
            .padding(.horizontal, 20).padding(.bottom, 6)
            if builder.working {
                Text(builder.activity.isEmpty ? "The builder is working." : "The builder is \(builder.activity).")
                    .font(Look.font(11)).foregroundStyle(Look.pink)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 6)
            }
            history
        }
        .background(Look.paper)
        .foregroundStyle(Look.ink)
        .task { await builder.refresh() }
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(Look.font(11)).tracking(0.8).foregroundStyle(Look.muted) }
    }

    private func action(_ title: String, _ color: Color, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(Look.font(12, .medium)).tracking(1).foregroundStyle(Look.paper)
                .padding(.horizontal, 16).padding(.vertical, 14).background(color, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    /// Every recorded state of the site, newest first. Tapping one makes the site that again.
    private var history: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(builder.revisions.enumerated()), id: \.element.id) { index, revision in
                    Button {
                        Task { await builder.restore(revision) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(revision.message).font(Look.font(13)).lineLimit(2).multilineTextAlignment(.leading)
                            Text((revision.date?.formatted(date: .abbreviated, time: .shortened) ?? revision.time) + (index == 0 ? " · NOW" : " · RESTORE"))
                                .font(Look.font(10)).tracking(0.6).foregroundStyle(index == 0 ? Look.teal : Look.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                    }
                    .disabled(index == 0 || builder.working)
                    Divider()
                }
                Button { builder.startOver(); dismiss() } label: {
                    Text("NEW CONVERSATION").font(Look.font(11)).tracking(0.8).foregroundStyle(Look.muted).padding(.vertical, 16)
                }
            }
            .padding(.horizontal, 20)
        }
    }
}
