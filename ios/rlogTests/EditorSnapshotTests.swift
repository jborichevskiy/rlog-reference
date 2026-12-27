import UIKit
import Testing
@testable import rlog

/// Draws the note editor to a picture, to look at. Only runs when RLOG_SNAPSHOT_DIR is set.
@MainActor
struct EditorSnapshotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RLOG_SNAPSHOT_DIR"] != nil))
    func drawsTheEditor() async throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RLOG_SNAPSHOT_DIR"]!)
        let id = "aaaaaaaa-0000-4000-8000-000000000001"
        let path = MediaStore.relativePath(captureId: "snapshot", attachmentId: id, ext: "jpg")
        try Data(contentsOf: dir.appending(path: "photo.jpg")).write(to: try MediaStore.prepare(path))
        let text = """
            # Outdoor Computing 101

            Outdoor computing lets me take **some of the time** I spend indoors and move it *into nature*, during the most beautiful parts of the day. See [Supine Computing](https://mgsloan.com) and [[Daily note]].

            ![Flagstaff Summit, Boulder](attachment:\(id))

            ## Why

            - It lets me spend more time outdoors
            - [x] food tastes better outside
            - [ ] bring `a hat`

            > A quote that runs long enough to wrap onto a second line so the indent shows.

            ![Photo](attachment:\(id) "no location")

            The end.
            """
        for (name, width, cursor) in [("phone", 393.0, "some of"), ("pad", 900.0, "Flagstaff")] {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
            window.frame = CGRect(x: 0, y: 0, width: width, height: 1100)
            window.backgroundColor = UIColor(Theme.bg)
            let view = WritingView()
            view.backgroundColor = .clear
            view.frame = window.bounds
            window.addSubview(view)
            window.makeKeyAndVisible()
            view.cache.paths = [id: path]
            view.text = text
            view.becomeFirstResponder()
            view.selectedRange = NSRange(location: (text as NSString).range(of: cursor).location, length: 0)
            view.decorate()
            try await Task.sleep(for: .milliseconds(900))
            view.layoutIfNeeded()
            // The cursor is one height on every line of a wrapped paragraph, and on a list line.
            func caret(_ word: String) -> CGRect {
                let at = view.position(from: view.beginningOfDocument, offset: (text as NSString).range(of: word).location)!
                return view.caretRect(for: at)
            }
            print("CARET", width, caret("Outdoor computing lets"), caret("during the"), caret("It lets"), caret("Outdoor Computing 101"), caret("Why"))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { window.layer.render(in: $0.cgContext) }
            try image.pngData()!.write(to: dir.appending(path: "editor-\(name).png"))
        }
    }
}
