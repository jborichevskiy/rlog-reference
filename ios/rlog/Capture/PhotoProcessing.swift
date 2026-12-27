import UIKit

nonisolated enum PhotoProcessing {
    /// JPEG (not HEIC) so the inbox renders in any browser. Long edge capped at 4096 px.
    static func jpeg(from image: UIImage, maxEdge: CGFloat = 4096, quality: CGFloat = 0.8) -> Data? {
        let size = image.size
        let scale = min(1, maxEdge / max(size.width, size.height))
        guard scale < 1 else { return image.jpegData(compressionQuality: quality) }
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: quality)
    }
}
