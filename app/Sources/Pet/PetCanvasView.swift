import AppKit
import CoreGraphics
import QuartzCore

/// Renders sprite frames directly on a CALayer (with implicit animations disabled),
/// performs pixel-accurate transparent click-through hit testing, and disambiguates
/// drag vs single-click vs double-click interactions.
@MainActor
final class PetCanvasView: NSView {
    private static let dragThreshold: CGFloat = 4.0
    private static let alphaMaskDimension: Int = 64
    private static let alphaHitThreshold: UInt8 = 20

    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onDragMoved: ((CGPoint) -> Void)?
    var onDragEnded: ((CGPoint) -> Void)?
    var contextMenuProvider: (() -> NSMenu)?

    private var currentImage: CGImage?
    private var alphaMaskCache: [ObjectIdentifier: [UInt8]] = [:]

    private var dragStartMouseLocation: CGPoint = .zero
    private var dragStartWindowOrigin: CGPoint = .zero
    private var isDragging: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    /// Updates the displayed sprite frame without implicit Core Animation crossfade ghosting.
    func setFrameImage(_ image: CGImage) {
        currentImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
    }

    func clearAlphaMaskCache() {
        alphaMaskCache.removeAll()
    }

    // MARK: - Transparent Hit Testing

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }
        guard let image = currentImage else { return self }

        let imageRect = aspectFitRect(
            imageSize: CGSize(width: image.width, height: image.height),
            in: bounds
        )
        guard imageRect.contains(localPoint), imageRect.width > 0, imageRect.height > 0 else {
            return nil
        }

        let normX = (localPoint.x - imageRect.minX) / imageRect.width
        // NSView has bottom-left origin; alpha mask buffer uses top-left row order.
        let normY = 1.0 - ((localPoint.y - imageRect.minY) / imageRect.height)

        let alpha = sampleAlpha(of: image, normX: normX, normY: normY)
        return alpha > Self.alphaHitThreshold ? self : nil
    }

    private func aspectFitRect(imageSize: CGSize, in container: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              container.width > 0, container.height > 0 else {
            return container
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: container.midX - w * 0.5,
            y: container.midY - h * 0.5,
            width: w,
            height: h
        )
    }

    private func sampleAlpha(of image: CGImage, normX: CGFloat, normY: CGFloat) -> UInt8 {
        let mask = alphaMask(for: image)
        guard !mask.isEmpty else { return 255 }

        let dim = Self.alphaMaskDimension
        let px = max(0, min(dim - 1, Int(normX * CGFloat(dim))))
        let py = max(0, min(dim - 1, Int(normY * CGFloat(dim))))
        return mask[py * dim + px]
    }

    private func alphaMask(for image: CGImage) -> [UInt8] {
        let key = ObjectIdentifier(image)
        if let cached = alphaMaskCache[key] {
            return cached
        }

        let dim = Self.alphaMaskDimension
        var rgba = [UInt8](repeating: 0, count: dim * dim * 4)
        let ok = rgba.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let base = rawPtr.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: dim,
                height: dim,
                bitsPerComponent: 8,
                bytesPerRow: dim * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.clear(CGRect(x: 0, y: 0, width: dim, height: dim))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: dim, height: dim))
            return true
        }

        guard ok else { return [] }
        var buffer = [UInt8](repeating: 0, count: dim * dim)
        for i in 0..<(dim * dim) {
            buffer[i] = rgba[i * 4 + 3]
        }
        // Bound cache size in case sprite packs are swapped repeatedly.
        if alphaMaskCache.count > 64 {
            alphaMaskCache.removeAll(keepingCapacity: true)
        }
        alphaMaskCache[key] = buffer
        return buffer
    }

    // MARK: - Mouse Interaction (Drag vs Click vs Double-Click)

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let currentLocation = NSEvent.mouseLocation
        let dx = currentLocation.x - dragStartMouseLocation.x
        let dy = currentLocation.y - dragStartMouseLocation.y

        if !isDragging && hypot(dx, dy) >= Self.dragThreshold {
            isDragging = true
        }

        if isDragging {
            let newOrigin = CGPoint(
                x: dragStartWindowOrigin.x + dx,
                y: dragStartWindowOrigin.y + dy
            )
            window.setFrameOrigin(newOrigin)
            onDragMoved?(newOrigin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging {
            isDragging = false
            if let origin = window?.frame.origin {
                onDragEnded?(origin)
            }
            return
        }

        if event.clickCount == 2 {
            onDoubleClick?()
        } else if event.clickCount == 1 {
            onSingleClick?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }
}
