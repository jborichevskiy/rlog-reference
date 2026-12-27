import UIKit
import Testing
@testable import rlog

@MainActor
struct WritingViewTests {
    @Test func commandReturnUpdatesBinding() throws {
        var value = "tea"
        let delegate = NoteTextEditor.Coordinator(text: .init(get: { value }, set: { value = $0 }))
        let view = WritingView()
        view.delegate = delegate
        view.text = value
        view.selectedRange = NSRange(location: 3, length: 0)
        let command = try #require(view.keyCommands?.first { $0.input == "\r" })
        _ = view.perform(command.action, with: command)
        #expect(value == "- [ ] tea")
        #expect(view.selectedRange.location == 9)
    }
}
