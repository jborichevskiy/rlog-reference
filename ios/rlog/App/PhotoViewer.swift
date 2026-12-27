import SwiftUI
import UIKit

/// A capture's photos full screen: swipe between them, pinch or double-tap to zoom, drag
/// to pan, pull down (when not zoomed) or tap × to close.
struct PhotoViewer: View {
    let paths: [String]
    @State var index: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TabView(selection: $index) {
            ForEach(Array(paths.enumerated()), id: \.offset) { i, path in
                ZoomableImage(path: path) { dismiss() }
                    .ignoresSafeArea()
                    .tag(i)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: paths.count > 1 ? .automatic : .never))
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.4), in: Circle())
            }
            .padding(.trailing, 16)
            .accessibilityLabel("Close")
        }
        .statusBarHidden()
    }
}

/// A UIScrollView around the full-size image, which gives native pinch, pan and bounce.
private struct ZoomableImage: UIViewRepresentable {
    let path: String
    let onPullDown: () -> Void

    func makeUIView(context: Context) -> ZoomView {
        let view = ZoomView()
        view.onPullDown = onPullDown
        let url = MediaStore.url(for: path)
        Task {
            let image = await Task.detached { ImageFile.thumbnail(at: url, maxEdge: 4096) }.value
            if let image { view.show(UIImage(cgImage: image)) }
        }
        return view
    }

    func updateUIView(_ view: ZoomView, context: Context) { view.onPullDown = onPullDown }
}

final class ZoomView: UIScrollView, UIScrollViewDelegate {
    var onPullDown: () -> Void = {}
    private let imageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        backgroundColor = .black
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ image: UIImage) {
        imageView.image = image
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let size = imageView.image?.size, bounds.width > 0, zoomScale == minimumZoomScale else {
            center()
            return
        }
        // At 1× the image fits the screen; zooming goes up to its own pixels (at least 3×).
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        imageView.frame = CGRect(x: 0, y: 0, width: size.width * fit, height: size.height * fit)
        contentSize = imageView.frame.size
        minimumZoomScale = 1
        maximumZoomScale = max(3, 1 / fit / traitCollection.displayScale * 2)
        center()
    }

    /// Keeps the image centered when it's smaller than the screen.
    private func center() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        let pulled = -(contentOffset.y + contentInset.top)
        if zoomScale <= minimumZoomScale + 0.01, pulled > 90 || (pulled > 30 && velocity.y < -1.2) {
            onPullDown()
        }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = tap.location(in: imageView)
            let scale = min(maximumZoomScale, 2.5)
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }
}
