import AppKit

/// The app icon's starburst as a menu-bar template image: 1 pt squares on a 1.5 pt grid,
/// so at 2x each one is 2 px with a 1 px gap and stays crisp.
enum MenuBarIcon {
    /// Filled cells per row, as (first column, count), on a 13 × 11 grid.
    private static let rows: [[(Int, Int)]] = [
        [(5, 1)],
        [(4, 2)],
        [(4, 3), (9, 1)],
        [(3, 4), (8, 2)],
        [(1, 1), (3, 4), (8, 3)],
        [(0, 13)],
        [(1, 1), (3, 4), (8, 3)],
        [(3, 4), (8, 2)],
        [(4, 3), (9, 1)],
        [(4, 2)],
        [(5, 1)],
    ]

    static let image: NSImage = {
        let cell: CGFloat = 1.5, dot: CGFloat = 1
        let size = NSSize(width: 13 * cell, height: CGFloat(rows.count) * cell)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.setFill()
            for (y, runs) in rows.enumerated() {
                for (x, n) in runs {
                    for i in x..<(x + n) {
                        NSRect(x: CGFloat(i) * cell, y: CGFloat(y) * cell, width: dot, height: dot).fill()
                    }
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "rlog"
        return image
    }()
}
