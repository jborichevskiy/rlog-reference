import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Image files to JPEG with ImageIO, which works the same on iOS and macOS. A video
/// stands as its first frame.
nonisolated enum ImageFile {
    /// JPEG (not HEIC) so the inbox renders in any browser. The long edge is capped at
    /// `maxEdge` and the EXIF orientation is applied, so the result is upright.
    static func jpeg(at url: URL, maxEdge: Int = 4096, quality: Double = 0.8) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return jpeg(from: source, maxEdge: maxEdge, quality: quality)
    }

    /// A video's first frame as a JPEG: the still a page shows until the video plays.
    static func poster(at url: URL, maxEdge: Int = 2048, quality: Double = 0.8) -> Data? {
        videoFrame(at: url, maxEdge: maxEdge).flatMap { encode($0, quality: quality) }
    }

    static func jpeg(from data: Data, maxEdge: Int = 4096, quality: Double = 0.8) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return jpeg(from: source, maxEdge: maxEdge, quality: quality)
    }

    /// A photo as JPEG at full size, for the clipboard. A file that's already a JPEG goes
    /// out as it is; HEIC and PNG, which the photo library hands over untouched, are converted.
    static func asJPEG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .jpeg) == true {
            return try? Data(contentsOf: url)
        }
        return jpeg(from: source, maxEdge: 20_000, quality: 0.9)
    }

    private static func jpeg(from source: CGImageSource, maxEdge: Int, quality: Double) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return encode(image, quality: quality)
    }

    private static func encode(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

nonisolated extension ImageFile {
    /// An upright, downscaled image for display.
    static func thumbnail(at url: URL, maxEdge: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) { return image }
        return videoFrame(at: url, maxEdge: maxEdge)
    }

    static func thumbnail(from source: CGImageSource, maxEdge: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The first frame of a video the system can read (an MP4; not a WebM), upright and
    /// no larger than `maxEdge`.
    static func videoFrame(at url: URL, maxEdge: Int) -> CGImage? {
        // Not by its name: a video synced to a build from before videos was saved as ".m4a".
        guard url.pathExtension.lowercased() != "webm" else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        return try? generator.copyCGImage(at: .zero, actualTime: nil)
    }
}
