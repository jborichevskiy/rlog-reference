import SwiftUI
#if canImport(UIKit)
import UIKit
typealias PlatformColor = UIColor
#else
import AppKit
typealias PlatformColor = NSColor
#endif

/// rlog design tokens: Paper/Ink palette from the stylesheet, flipped for dark mode.

/// Nonisolated: SwiftUI resolves dynamic colors off the main thread, and the module
/// defaults to MainActor, which would trap in the trait-collection closure.
nonisolated enum Theme {
    static let bg = dynamic(light: 0xE8E1D3, dark: 0x161212)
    static let fg = dynamic(light: 0x161212, dark: 0xE8E1D3)
    static let muted = dynamic(light: 0x5A514C, dark: 0xA39A8F)
    static let surface = dynamic(light: 0xDED6C6, dark: 0x221C1C)
    /// Filled buttons: Ink on paper, Paper on ink.
    static let solid = fg
    static let onSolid = bg

    static let ink = Color(hex: 0x161212)
    static let teal = Color(hex: 0x3E9E8C)
    static let ochre = Color(hex: 0xE3A73B)
    static let pink = Color(hex: 0xE2456B)

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("JetBrains Mono", size: size).weight(weight)
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        #if canImport(UIKit)
        Color(UIColor { @Sendable traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
        #else
        Color(nsColor: NSColor(name: nil) { @Sendable appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        })
        #endif
    }
}

nonisolated extension Color {
    #if canImport(UIKit)
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
    #else
    init(hex: UInt32) { self.init(nsColor: NSColor(hex: hex)) }
    #endif
}

nonisolated extension PlatformColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Text {
    /// Small caps-style label: 10pt, tracked, muted.
    func label() -> some View {
        font(Theme.font(10)).tracking(1.3).foregroundStyle(Theme.muted)
    }
}

extension Date {
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "h:mm a"
        return f
    }()

    /// "2:41 PM": always 12-hour, whatever the locale says.
    var clock: String { Self.clockFormatter.string(from: self) }

    /// "TODAY", "YESTERDAY", else "THU, OCT 22".
    var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(self) { return "TODAY" }
        if cal.isDateInYesterday(self) { return "YESTERDAY" }
        return formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()).uppercased()
    }
}
