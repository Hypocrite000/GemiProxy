import AppKit
import CoreGraphics

/// Borderless, transparent, non-activating floating panel for the Desktop Pet.
/// Never steals keyboard focus, stays visible across all Spaces and full-screen apps,
/// and remains visible when the menu-bar-only host app is deactivated.
@MainActor
final class PetPanel: NSPanel {
    static let snapThreshold: CGFloat = 16.0
    static let defaultMargin: CGFloat = 24.0

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(size: CGSize) {
        let initialRect = NSRect(origin: .zero, size: size)
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]
    }

    /// Applies focus ghost pass-through mode (semi-transparent + click-through).
    func setGhostMode(_ enabled: Bool) {
        ignoresMouseEvents = enabled
        alphaValue = enabled ? 0.45 : 1.0
    }

    /// Restores a persisted origin or places the pet at the bottom-right corner of the main screen.
    func restoreOrPlaceDefault(savedOrigin: CGPoint?) {
        if let saved = savedOrigin {
            setFrameOrigin(saved)
            clampToVisibleScreen(snapToEdges: false)
            return
        }

        let targetFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = CGPoint(
            x: targetFrame.maxX - frame.width - Self.defaultMargin,
            y: targetFrame.minY + Self.defaultMargin
        )
        setFrameOrigin(origin)
        clampToVisibleScreen(snapToEdges: false)
    }

    /// Resizes the panel smoothly while keeping its bottom-center anchor stable, then clamps on screen.
    func applyScale(_ scale: Double, basePointSize: Double) {
        let side = max(64.0, (basePointSize * scale).rounded())
        let oldFrame = frame
        let newOrigin = CGPoint(
            x: oldFrame.midX - side * 0.5,
            y: oldFrame.minY
        )
        setFrame(NSRect(origin: newOrigin, size: CGSize(width: side, height: side)), display: true)
        clampToVisibleScreen(snapToEdges: false)
    }

    /// Snaps gently to screen edges (when requested) and clamps the entire panel inside a visible screen.
    @discardableResult
    func clampToVisibleScreen(snapToEdges: Bool) -> CGPoint {
        guard let screen = bestScreenForCurrentFrame() else {
            return frame.origin
        }

        let visible = screen.visibleFrame
        let size = frame.size
        var x = frame.origin.x
        var y = frame.origin.y

        let minX = visible.minX
        let maxX = max(minX, visible.maxX - size.width)
        let minY = visible.minY
        let maxY = max(minY, visible.maxY - size.height)

        x = min(max(x, minX), maxX)
        y = min(max(y, minY), maxY)

        if snapToEdges {
            if abs(x - minX) <= Self.snapThreshold { x = minX }
            else if abs(x - maxX) <= Self.snapThreshold { x = maxX }

            if abs(y - minY) <= Self.snapThreshold { y = minY }
            else if abs(y - maxY) <= Self.snapThreshold { y = maxY }
        }

        let clamped = CGPoint(x: x.rounded(), y: y.rounded())
        if clamped != frame.origin {
            setFrameOrigin(clamped)
        }
        return clamped
    }

    private func bestScreenForCurrentFrame() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let containing = screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }

        // Fallback: choose the screen with the largest intersection area, else main screen.
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in screens {
            let intersection = screen.visibleFrame.intersection(frame)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = screen
                }
            }
        }
        return bestScreen ?? NSScreen.main ?? screens.first
    }
}
