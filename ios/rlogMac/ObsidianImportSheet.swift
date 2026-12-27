import AppKit
import SwiftUI

/// File → Import Obsidian Folder…: pick the vault, see what would come in and what would
/// be left out, then import. Nothing is written before the Import button.
struct ObsidianImportSheet: View {
    @Environment(MacModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var plan: ObsidianImport?
    @State private var imported: Int?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("IMPORT FROM OBSIDIAN").label()
            if let imported {
                Text("Imported \(imported) note\(imported == 1 ? "" : "s"). They sync like any other note.")
                    .font(Theme.font(13))
            } else if let plan {
                summary(plan)
            } else {
                Text("Choose a vault’s folder. Its Markdown files become notes, and files named like a day become daily notes. Pictures a note embeds come with it.")
                    .font(Theme.font(13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(Theme.font(11)).foregroundStyle(Theme.pink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Spacer()
                button(imported == nil ? "CANCEL" : "DONE") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if imported == nil {
                    button(plan == nil ? "CHOOSE FOLDER…" : "CHOOSE ANOTHER…", action: choose)
                    if let plan, !plan.incoming.isEmpty {
                        button("IMPORT \(plan.incoming.count) NOTE\(plan.incoming.count == 1 ? "" : "S")") { run(plan) }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(Theme.bg)
        .foregroundStyle(Theme.fg)
    }

    private func summary(_ plan: ObsidianImport) -> some View {
        let missing = plan.incoming.reduce(0) { $0 + $1.missing.count }
        return VStack(alignment: .leading, spacing: 12) {
            Text(plan.folder.path).font(Theme.font(11)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
            Text("\(plan.incoming.count) to import · \(plan.imageCount) picture\(plan.imageCount == 1 ? "" : "s") · \(plan.skipped.count) left out"
                + (missing > 0 ? " · \(missing) embedded picture\(missing == 1 ? "" : "s") not found" : ""))
                .font(Theme.font(13, .medium)).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.items) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.path).font(Theme.font(12)).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(item.skip == nil ? Theme.fg : Theme.muted)
                            Spacer()
                            Text((item.skip ?? (item.day == nil ? "Note" : "Daily note")).uppercased()).label().lineLimit(1)
                        }
                    }
                }
                .padding(12)
            }
            .frame(height: 280)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.font(11, .bold)).tracking(1.1).padding(.horizontal, 14).frame(height: 32)
        }
        .buttonStyle(OutlineButtonStyle(radius: 10))
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the Obsidian vault’s folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            plan = try ObsidianImport.scan(url, db: model.db)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func run(_ plan: ObsidianImport) {
        do {
            imported = try plan.run(db: model.db)
            error = nil
            model.kick()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
