import AppKit
import SwiftUI

private enum BubbleArrowEdge {
    case bottom // Bubble sits above the pet; arrow points down to the pet
    case top    // Bubble flips below the pet; arrow points up to the pet
}

private struct BubbleArrowShape: Shape {
    let pointsUp: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if pointsUp {
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}

private struct BubbleContentView: View {
    let message: BubbleMessage
    let arrowEdge: BubbleArrowEdge
    let arrowOffsetX: CGFloat
    let minContentWidth: CGFloat
    let maxContentWidth: CGFloat?

    private var accentColor: Color {
        switch message.style {
        case .info:     return Color(red: 0.44, green: 0.56, blue: 0.98)
        case .working:  return Color(red: 0.16, green: 0.72, blue: 0.66)
        case .alert:    return Color(red: 0.95, green: 0.34, blue: 0.30)
        case .cheering: return Color(red: 0.96, green: 0.68, blue: 0.18)
        }
    }

    private var iconName: String {
        switch message.style {
        case .info:     return "sparkles"
        case .working:  return "gearshape.fill"
        case .alert:    return "exclamationmark.triangle.fill"
        case .cheering: return "star.fill"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if arrowEdge == .top {
                arrowView(pointsUp: true)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(accentColor)
                    Text(message.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(nsColor: .labelColor))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if let detail = message.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 14))
                        .foregroundColor(Color(nsColor: .secondaryLabelColor))
                        .multilineTextAlignment(.leading)
                        .lineLimit(4)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(minWidth: minContentWidth, maxWidth: maxContentWidth, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.95))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.45), lineWidth: 1.2)
            )
            .shadow(color: Color.black.opacity(0.16), radius: 6, x: 0, y: 2)

            if arrowEdge == .bottom {
                arrowView(pointsUp: false)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func arrowView(pointsUp: Bool) -> some View {
        BubbleArrowShape(pointsUp: pointsUp)
            .fill(Color(nsColor: .windowBackgroundColor).opacity(0.95))
            .overlay(
                BubbleArrowShape(pointsUp: pointsUp)
                    .stroke(accentColor.opacity(0.45), lineWidth: 1.0)
            )
            .frame(width: 14, height: 7)
            .offset(x: arrowOffsetX)
    }
}

/// Child NSPanel hosting a SwiftUI speech bubble attached to `PetPanel` via `addChildWindow`.
/// Automatically flips below the pet near the top screen edge and clamps horizontally within `visibleFrame`.
@MainActor
final class BubblePanel: NSPanel {
    private static let verticalGap: CGFloat = 2.0
    private static let screenPadding: CGFloat = 8.0

    private let hostingController: NSHostingController<AnyView>
    private weak var attachedParent: NSPanel?
    private var currentMessage: BubbleMessage?
    private var currentArrowEdge: BubbleArrowEdge = .bottom
    private var currentArrowOffsetX: CGFloat = 0
    private var currentMaxContentWidth: CGFloat = 288
    private var currentContentSize: CGSize = .zero
    private var autoHideTimer: DispatchSourceTimer?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        self.hostingController = NSHostingController(rootView: AnyView(EmptyView()))
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 56),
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
        ignoresMouseEvents = true
        isMovable = false
        isReleasedWhenClosed = false
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]

        let hostingView = hostingController.view
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        if #available(macOS 13.0, *) {
            // Size the panel explicitly from two-pass measurement instead of intrinsicContentSize,
            // which underestimates wrapped multiline Text height on NSHostingView.
            hostingController.sizingOptions = []
        }
        contentView = hostingView
    }

    var isShowingBubble: Bool {
        currentMessage != nil && isVisible
    }

    /// Displays or updates the bubble anchored to `petPanel`, optionally auto-hiding after `autoHideAfter` seconds.
    func show(message: BubbleMessage, relativeTo petPanel: NSPanel, autoHideAfter: TimeInterval? = nil) {
        cancelAutoHideTimer()
        currentMessage = message
        currentMaxContentWidth = computeMaxContentWidth(for: petPanel)
        renderContent(
            message: message,
            arrowEdge: currentArrowEdge,
            arrowOffsetX: currentArrowOffsetX,
            maxContentWidth: currentMaxContentWidth
        )
        reposition(relativeTo: petPanel)

        if attachedParent !== petPanel {
            detachFromParent()
            petPanel.addChildWindow(self, ordered: .above)
            attachedParent = petPanel
        }
        orderFrontRegardless()

        if let delay = autoHideAfter, delay > 0 {
            scheduleAutoHide(after: delay)
        }
    }

    /// Hides and detaches the bubble from its parent panel.
    func hide() {
        cancelAutoHideTimer()
        currentMessage = nil
        detachFromParent()
        orderOut(nil)
    }

    /// Recomputes bubble origin, flips below the pet if near the top edge, and clamps inside the visible screen.
    func reposition(relativeTo petPanel: NSPanel) {
        guard let message = currentMessage else { return }

        let targetMaxWidth = computeMaxContentWidth(for: petPanel)
        if abs(targetMaxWidth - currentMaxContentWidth) > 1.0 || currentContentSize.width <= 0 || currentContentSize.height <= 0 {
            currentMaxContentWidth = targetMaxWidth
            renderContent(
                message: message,
                arrowEdge: currentArrowEdge,
                arrowOffsetX: currentArrowOffsetX,
                maxContentWidth: currentMaxContentWidth
            )
        }

        var size = currentContentSize
        guard size.width > 0, size.height > 0 else { return }

        let petFrame = petPanel.frame
        let screen = screenFor(rect: petFrame)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        // Decide vertical placement: prefer above the pet, flip below if clipped by top edge.
        let aboveY = petFrame.maxY + Self.verticalGap
        let belowY = petFrame.minY - size.height - Self.verticalGap
        let arrowEdge: BubbleArrowEdge
        var originY: CGFloat

        if aboveY + size.height <= visible.maxY - Self.screenPadding {
            arrowEdge = .bottom
            originY = aboveY
        } else if belowY >= visible.minY + Self.screenPadding {
            arrowEdge = .top
            originY = belowY
        } else {
            arrowEdge = .bottom
            originY = min(max(aboveY, visible.minY + Self.screenPadding), visible.maxY - size.height - Self.screenPadding)
        }

        // Center horizontally over the pet, then clamp within screen horizontal bounds.
        let idealX = petFrame.midX - size.width * 0.5
        let minX = visible.minX + Self.screenPadding
        let maxX = max(minX, visible.maxX - size.width - Self.screenPadding)
        let originX = min(max(idealX, minX), maxX)

        // Shift the little arrow so it still points toward the pet's horizontal center.
        let bubbleMidX = originX + size.width * 0.5
        let maxArrowOffset = max(0, (size.width - 48) * 0.5)
        let arrowOffsetX = min(max(petFrame.midX - bubbleMidX, -maxArrowOffset), maxArrowOffset)

        if arrowEdge != currentArrowEdge || abs(arrowOffsetX - currentArrowOffsetX) > 1.0 {
            currentArrowEdge = arrowEdge
            currentArrowOffsetX = arrowOffsetX
            renderContent(
                message: message,
                arrowEdge: arrowEdge,
                arrowOffsetX: arrowOffsetX,
                maxContentWidth: currentMaxContentWidth
            )
            if currentContentSize.width > 0, currentContentSize.height > 0 {
                size = currentContentSize
                if arrowEdge == .top {
                    originY = max(visible.minY + Self.screenPadding, petFrame.minY - size.height - Self.verticalGap)
                }
            }
        }

        let targetFrame = NSRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: ceil(size.width),
            height: ceil(size.height)
        )
        if frame != targetFrame {
            setFrame(targetFrame, display: true)
        }
    }

    private func computeMaxContentWidth(for petPanel: NSPanel) -> CGFloat {
        let petFrame = petPanel.frame
        let screen = screenFor(rect: petFrame)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let desired = (petFrame.width * 1.8).rounded()
        let screenCap = max(200, visible.width - Self.screenPadding * 2 - 24)
        return min(max(desired, 220), min(460, screenCap))
    }

    /// Measures the bubble using two passes: shrink-wraps short content between min/max width,
    /// then queries exact wrapped height for that concrete width via `sizeThatFits(in:)`.
    private func measureContentSize(
        message: BubbleMessage,
        arrowEdge: BubbleArrowEdge,
        arrowOffsetX: CGFloat,
        maxContentWidth: CGFloat
    ) -> CGSize {
        let minContentWidth = min(140, maxContentWidth)
        let minPanelWidth = minContentWidth + 16
        let maxPanelWidth = maxContentWidth + 16

        let widthProbe = NSHostingController(
            rootView: BubbleContentView(
                message: message,
                arrowEdge: arrowEdge,
                arrowOffsetX: arrowOffsetX,
                minContentWidth: minContentWidth,
                maxContentWidth: nil
            )
        )
        let idealSize = widthProbe.sizeThatFits(
            in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        )
        let targetWidth = ceil(min(max(idealSize.width, minPanelWidth), maxPanelWidth))
        let fitted = hostingController.sizeThatFits(
            in: CGSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        return CGSize(width: targetWidth, height: ceil(max(fitted.height, 0)))
    }

    private func renderContent(
        message: BubbleMessage,
        arrowEdge: BubbleArrowEdge,
        arrowOffsetX: CGFloat,
        maxContentWidth: CGFloat
    ) {
        hostingController.rootView = AnyView(
            BubbleContentView(
                message: message,
                arrowEdge: arrowEdge,
                arrowOffsetX: arrowOffsetX,
                minContentWidth: min(140, maxContentWidth),
                maxContentWidth: maxContentWidth
            )
        )
        hostingController.view.layoutSubtreeIfNeeded()
        currentContentSize = measureContentSize(
            message: message,
            arrowEdge: arrowEdge,
            arrowOffsetX: arrowOffsetX,
            maxContentWidth: maxContentWidth
        )
    }

    private func detachFromParent() {
        if let parent = attachedParent {
            parent.removeChildWindow(self)
            attachedParent = nil
        }
    }

    private func screenFor(rect: NSRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return match
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func scheduleAutoHide(after delay: TimeInterval) {
        cancelAutoHideTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.hide()
            }
        }
        autoHideTimer = timer
        timer.resume()
    }

    private func cancelAutoHideTimer() {
        autoHideTimer?.cancel()
        autoHideTimer = nil
    }
}
