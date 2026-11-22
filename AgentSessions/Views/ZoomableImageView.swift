import AppKit
import SwiftUI

/// An image viewed the way Preview shows one: pinch to zoom, scroll with two
/// fingers to pan, smart zoom (double-tap with two fingers) between fitting the
/// pane and full size, and rotate with two fingers, which settles on the nearest
/// quarter turn when the fingers lift.
///
/// Magnification is AppKit's own (`NSScrollView.allowsMagnification`), so the
/// gesture keeps the system's feel: it tracks the pointer and springs back at the
/// limits. The image fits the pane until the user zooms, and switching to another
/// image fits again with no rotation.
struct ZoomableImageView: NSViewRepresentable {
    let image: NSImage
    /// A new id starts over: fit, unrotated.
    let itemID: String
    /// A small stand-in (the grid thumbnail) may be scaled up to fill the pane;
    /// a full image never fits past its own size, where it would only blur.
    let allowsUpscaleToFit: Bool

    func makeNSView(context: Context) -> ZoomableImageScrollView {
        ZoomableImageScrollView()
    }

    func updateNSView(_ view: ZoomableImageScrollView, context: Context) {
        view.show(image, itemID: itemID, allowsUpscaleToFit: allowsUpscaleToFit)
    }
}

final class ZoomableImageScrollView: NSScrollView {
    private let imageView = RotatableImageView()
    private var itemID: String?
    private var allowsUpscaleToFit = false
    /// Magnification follows the pane's size until the user zooms.
    private var followsPaneSize = true
    /// Degrees turned so far by the rotate gesture in progress.
    private var gestureRotation: CGFloat = 0
    private static let fitInset: CGFloat = 20

    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView()
        contentView.drawsBackground = false
        documentView = imageView
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        // Pan freely, as Preview does, rather than locking to the dominant axis.
        usesPredominantAxisScrolling = false
        allowsMagnification = true
        minMagnification = 0.02
        maxMagnification = 16
        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyEnded),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ image: NSImage, itemID: String, allowsUpscaleToFit: Bool) {
        let isNewItem = itemID != self.itemID
        guard isNewItem || image !== imageView.image || allowsUpscaleToFit != self.allowsUpscaleToFit else { return }
        self.itemID = itemID
        self.allowsUpscaleToFit = allowsUpscaleToFit
        if isNewItem {
            imageView.quarterTurns = 0
            followsPaneSize = true
        }
        imageView.image = image
        // The full image replacing its thumbnail keeps a zoom the user chose.
        if followsPaneSize { fitToPane() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if followsPaneSize { fitToPane() }
    }

    // MARK: Zoom

    private var fitMagnification: CGFloat {
        let content = imageView.frame.size
        let available = NSSize(width: max(1, bounds.width - Self.fitInset * 2),
                               height: max(1, bounds.height - Self.fitInset * 2))
        guard content.width > 0, content.height > 0 else { return 1 }
        var scale = min(available.width / content.width, available.height / content.height)
        if !allowsUpscaleToFit { scale = min(scale, 1) }
        return min(max(scale, minMagnification), maxMagnification)
    }

    private func fitToPane(animated: Bool = false) {
        followsPaneSize = true
        let target = fitMagnification
        let center = NSPoint(x: imageView.bounds.midX, y: imageView.bounds.midY)
        if animated {
            animator().setMagnification(target, centeredAt: center)
        } else {
            setMagnification(target, centeredAt: center)
        }
    }

    @objc private func liveMagnifyEnded() {
        followsPaneSize = abs(magnification - fitMagnification) < 0.001
    }

    /// Two-finger double-tap: from fit to full size (twice the fit for an image
    /// that already shows at full size) around the pointer, and back.
    override func smartMagnify(with event: NSEvent) {
        if followsPaneSize {
            let fit = fitMagnification
            let target = min(maxMagnification, fit < 0.99 ? 1 : fit * 2)
            let point = imageView.convert(event.locationInWindow, from: nil)
            followsPaneSize = false
            animator().setMagnification(target, centeredAt: point)
        } else {
            fitToPane(animated: true)
        }
    }

    // MARK: Rotate

    override func rotate(with event: NSEvent) {
        switch event.phase {
        case .began:
            gestureRotation = 0
        case .ended, .cancelled:
            let turns = event.phase == .cancelled ? 0 : Int((gestureRotation / 90).rounded())
            gestureRotation = 0
            imageView.liveRotation = 0
            imageView.quarterTurns += turns
            if followsPaneSize { fitToPane() }
            return
        default:
            break
        }
        gestureRotation += CGFloat(event.rotation)
        imageView.liveRotation = gestureRotation
    }
}

/// Keeps an image smaller than the pane in its middle instead of the corner.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width {
            rect.origin.x = (document.frame.width - rect.width) / 2
        }
        if rect.height > document.frame.height {
            rect.origin.y = (document.frame.height - rect.height) / 2
        }
        return rect
    }
}

/// The scroll view's document: as large as the image after its quarter turns,
/// drawing the image in a layer turned about its center. The live angle of a
/// rotate gesture only turns the layer, so it costs no redraw.
private final class RotatableImageView: NSView {
    var image: NSImage? { didSet { updateGeometry() } }
    /// Counterclockwise, as the gesture reports it.
    var quarterTurns = 0 { didSet { updateGeometry() } }
    /// Degrees, counterclockwise.
    var liveRotation: CGFloat = 0 { didSet { applyRotation() } }

    private let imageLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.minificationFilter = .trilinear
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContents()
    }

    private func updateContents() {
        guard let image else {
            imageLayer.contents = nil
            return
        }
        // A CGImage, decoded once, which the GPU scales. NSImage's own layer
        // contents redraw the image on the CPU at every new zoom level, which
        // took the whole main thread during a pinch.
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
        imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func updateGeometry() {
        let size = image?.size ?? .zero
        let sideways = quarterTurns % 2 != 0
        setFrameSize(sideways ? NSSize(width: size.height, height: size.width) : size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateContents()
        imageLayer.bounds = CGRect(origin: .zero, size: size)
        imageLayer.position = CGPoint(x: frame.width / 2, y: frame.height / 2)
        imageLayer.setAffineTransform(rotation)
        CATransaction.commit()
    }

    private func applyRotation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.setAffineTransform(rotation)
        CATransaction.commit()
    }

    private var rotation: CGAffineTransform {
        let degrees = CGFloat(quarterTurns) * 90 + liveRotation
        return CGAffineTransform(rotationAngle: degrees * .pi / 180)
    }
}
