import SwiftUI

/// Tiny bitmap icons drawn on a grid. Each row lists filled runs as (x, width).
struct PixelIcon: View {
    let rows: [[(Int, Int)]]
    let gridWidth: Int
    var size: CGFloat = 14

    var body: some View {
        Canvas { ctx, canvasSize in
            let cell = canvasSize.width / CGFloat(gridWidth)
            for (y, runs) in rows.enumerated() {
                for (x, w) in runs {
                    ctx.fill(Path(CGRect(x: CGFloat(x) * cell, y: CGFloat(y) * cell,
                                         width: CGFloat(w) * cell, height: cell)),
                             with: .foreground)
                }
            }
        }
        .frame(width: size, height: size * CGFloat(rows.count) / CGFloat(gridWidth))
        .accessibilityHidden(true)
    }

    static let location = PixelIcon(rows: [
        [(10, 2)], [(8, 4)], [(6, 6)], [(4, 7)], [(2, 9)], [(0, 10)],
        [(5, 5)], [(5, 4)], [(5, 4)], [(5, 3)], [(5, 2)], [(5, 1)],
    ], gridWidth: 12, size: 13)

    static let waveform = PixelIcon(rows: [
        [(2, 1)], [(2, 1), (4, 1)], [(0, 1), (2, 1), (4, 1), (6, 1)],
        [(0, 1), (2, 1), (4, 1), (6, 1)], [(2, 1), (4, 1)], [(2, 1)],
    ], gridWidth: 7, size: 14)

    static let photo = PixelIcon(rows: [
        [(0, 7)], [(0, 1), (6, 1)], [(0, 1), (3, 1), (6, 1)],
        [(0, 1), (2, 3), (6, 1)], [(0, 1), (1, 5), (6, 1)], [(0, 7)],
    ], gridWidth: 7, size: 14)

    static let camera = PixelIcon(rows: [
        [(3, 4)], [(0, 10)], [(0, 1), (9, 1)], [(0, 1), (4, 2), (9, 1)],
        [(0, 1), (4, 2), (9, 1)], [(0, 1), (9, 1)], [(0, 10)],
    ], gridWidth: 10, size: 20)

    static let search = PixelIcon(rows: [
        [(2, 3)], [(1, 1), (5, 1)], [(0, 1), (6, 1)], [(0, 1), (6, 1)], [(0, 1), (6, 1)],
        [(1, 1), (5, 1)], [(2, 3), (6, 1)], [(7, 2)], [(7, 2)], [(9, 2)], [(9, 2)],
    ], gridWidth: 11, size: 18)

    static let question = PixelIcon(rows: [
        [(1, 3)], [(0, 1), (4, 1)], [(4, 1)], [(3, 1)], [(2, 1)], [], [(2, 1)],
    ], gridWidth: 5, size: 10)

    /// Lines of text.
    static let lines = PixelIcon(rows: [
        [(0, 9)], [], [], [(0, 6)], [], [], [(0, 8)],
    ], gridWidth: 9, size: 18)

    static let clipboard = PixelIcon(rows: [
        [(2, 3)], [(0, 7)], [(0, 1), (6, 1)], [(0, 1), (2, 3), (6, 1)],
        [(0, 1), (6, 1)], [(0, 1), (2, 3), (6, 1)], [(0, 1), (6, 1)], [(0, 7)],
    ], gridWidth: 7, size: 14)

    static let check = PixelIcon(rows: [
        [(5, 1)], [(4, 1)], [(0, 1), (3, 1)], [(1, 1), (2, 1)],
    ], gridWidth: 6, size: 12)
}
