import GRDB
import SwiftUI

/// One note in a window of its own, so the main window is free for captures, the map or Ask.
/// A note has at most one: asking again brings its window forward.
struct NoteWindow: View {
    static let id = "note"

    @Binding var target: NoteTarget?
    @Environment(MacModel.self) private var model
    @State private var name = ""

    var body: some View {
        Group {
            if let target {
                NotebookEditor(db: model.db, target: target, sync: model.sync, syncStatus: model.syncStatus,
                               openNote: { self.target = $0 }, openCapture: showCapture,
                               onDeleted: { self.target = nil })
                    .id(target)
                    .task(id: target) { await observeName(target) }
            } else {
                Text("This note is gone.").font(Theme.font(13)).foregroundStyle(Theme.muted)
            }
        }
        .frame(minWidth: 380, maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
        .background(Theme.bg.ignoresSafeArea())
        .foregroundStyle(Theme.fg)
        .navigationTitle(name.isEmpty ? "Note" : name)
    }

    /// A linked capture belongs to the main window's list, so show it there.
    private func showCapture(_ id: String) {
        guard let capture = try? model.db.writer.read({ try Capture.fetchOne($0, key: id) }) else { return }
        model.openSource = capture
        AppDelegate.showMainWindow()
    }

    /// The window's title follows the note's, for the Window menu and Mission Control.
    private func observeName(_ target: NoteTarget) async {
        name = target.day ?? ""
        let id = target.id
        let observation = ValueObservation.tracking { try Capture.fetchOne($0, key: id)?.noteName }.removeDuplicates()
        do {
            for try await found in observation.values(in: model.db.writer) { name = found ?? target.day ?? "New Note" }
        } catch {}
    }
}
