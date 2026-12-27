import SwiftUI
import Testing
@testable import rlog

/// Screens with fixed controls at the bottom must keep them on screen however much
/// unbounded content (a transcript, a note) piles up above them.
@MainActor
struct LayoutTests {
    static let phone = CGSize(width: 390, height: 844)
    static let longText = Array(repeating: "and then I kept talking for a while longer,", count: 300)
        .joined(separator: " ")

    /// Height SwiftUI settles on for `view` when offered `size`.
    func fittedHeight(_ view: some View, in size: CGSize = phone) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: size).height
    }

    @Test func fadingTailNeverExceedsItsSpace() {
        let tail = FadingTail { Text(Self.longText).font(Theme.font(20, .light)) }
        #expect(fittedHeight(tail, in: CGSize(width: 390, height: 300)) <= 300)
    }

    /// The capture screen's shape: header, growing transcript, then fixed note/photos/buttons.
    @Test func longTranscriptLeavesControlsOnScreen() {
        let screen = VStack(spacing: 18) {
            Color.red.frame(height: 20)
            VStack(spacing: 14) {
                FadingTail { Text(Self.longText).font(Theme.font(20, .light)).lineSpacing(9) }
                Color.blue.frame(height: 44)
            }
            .frame(minHeight: 0, maxHeight: .infinity)
            Color.green.frame(height: 76 + 64 + 68)
        }
        #expect(fittedHeight(screen) <= Self.phone.height)
    }

    /// The pattern that caused the bug, kept as proof the check above can fail.
    @Test func fixedSizeTextOverflowsWithoutFadingTail() {
        let screen = VStack(spacing: 18) {
            Text(Self.longText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity, alignment: .bottom)
            Color.green.frame(height: 208)
        }
        #expect(fittedHeight(screen) > Self.phone.height)
    }
}
