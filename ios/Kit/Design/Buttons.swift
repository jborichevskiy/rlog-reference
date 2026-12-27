import SwiftUI

/// Chunky filled button: STOP, DONE, SYNC NOW.
struct ChunkyButtonStyle: ButtonStyle {
    var fill: Color = Theme.solid
    var text: Color = Theme.onSolid
    var height: CGFloat = 68
    var fontSize: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(fontSize, .bold))
            .tracking(fontSize / 10)
            .foregroundStyle(text)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(fill, in: RoundedRectangle(cornerRadius: 14))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// Hairline-outlined button: HISTORY, SETTINGS, CAMERA, TEST.
struct OutlineButtonStyle: ButtonStyle {
    var radius: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Theme.fg)
            .background(configuration.isPressed ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.fg, lineWidth: 1.5))
    }
}
