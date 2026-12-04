import AppKit

enum StatusIcon {
    /// Loads the bundled `TrayIconTemplate.png` / `TrayIconTemplate@2x.png` (automatically adapts
    /// to macOS Light and Dark menu bars via `isTemplate = true`), with vector fallback.
    static func make(enabled: Bool) -> NSImage {
        if let img = Bundle.main.image(forResource: NSImage.Name("TrayIconTemplate")) {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            return img
        }
        return makeFallbackVector(enabled: enabled)
    }

    private static func makeFallbackVector(enabled: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setFill()
            NSColor.labelColor.setStroke()

            // Minimalist cat head path (origin bottom-left, 18x18pt)
            let cat = NSBezierPath()
            // Start at left cheek
            cat.move(to: NSPoint(x: 2.3, y: 7.5))
            // Left ear outer edge -> tip -> inner dip
            cat.line(to: NSPoint(x: 3.0, y: 14.4))
            cat.curve(
                to: NSPoint(x: 6.4, y: 12.2),
                controlPoint1: NSPoint(x: 4.1, y: 14.5),
                controlPoint2: NSPoint(x: 5.5, y: 13.3)
            )
            // Top of head between ears
            cat.curve(
                to: NSPoint(x: 10.2, y: 12.2),
                controlPoint1: NSPoint(x: 7.6, y: 12.5),
                controlPoint2: NSPoint(x: 9.0, y: 12.5)
            )
            // Right ear inner -> tip -> outer edge
            cat.curve(
                to: NSPoint(x: 13.6, y: 14.4),
                controlPoint1: NSPoint(x: 11.1, y: 13.3),
                controlPoint2: NSPoint(x: 12.5, y: 14.5)
            )
            cat.line(to: NSPoint(x: 14.3, y: 7.5))
            // Rounded right cheek -> chin -> left cheek
            cat.curve(
                to: NSPoint(x: 8.3, y: 2.1),
                controlPoint1: NSPoint(x: 14.5, y: 4.1),
                controlPoint2: NSPoint(x: 11.8, y: 2.1)
            )
            cat.curve(
                to: NSPoint(x: 2.3, y: 7.5),
                controlPoint1: NSPoint(x: 4.8, y: 2.1),
                controlPoint2: NSPoint(x: 2.1, y: 4.1)
            )
            cat.close()

            // Four-pointed Gemini sparkle helper
            func sparklePath(center: NSPoint, radius r: CGFloat) -> NSBezierPath {
                let p = NSBezierPath()
                let k = r * 0.24
                p.move(to: NSPoint(x: center.x, y: center.y + r))
                p.curve(
                    to: NSPoint(x: center.x + r, y: center.y),
                    controlPoint1: NSPoint(x: center.x + k, y: center.y + k),
                    controlPoint2: NSPoint(x: center.x + k, y: center.y + k)
                )
                p.curve(
                    to: NSPoint(x: center.x, y: center.y - r),
                    controlPoint1: NSPoint(x: center.x + k, y: center.y - k),
                    controlPoint2: NSPoint(x: center.x + k, y: center.y - k)
                )
                p.curve(
                    to: NSPoint(x: center.x - r, y: center.y),
                    controlPoint1: NSPoint(x: center.x - k, y: center.y - k),
                    controlPoint2: NSPoint(x: center.x - k, y: center.y - k)
                )
                p.curve(
                    to: NSPoint(x: center.x, y: center.y + r),
                    controlPoint1: NSPoint(x: center.x - k, y: center.y + k),
                    controlPoint2: NSPoint(x: center.x - k, y: center.y + k)
                )
                p.close()
                return p
            }

            if enabled {
                // Solid cat with a Gemini sparkle cut out of the forehead/center
                let innerSpark = sparklePath(center: NSPoint(x: 8.3, y: 7.3), radius: 2.9)
                cat.append(innerSpark)
                cat.windingRule = .evenOdd
                cat.fill()

                // Floating Gemini sparkle at top-right
                let outerSpark = sparklePath(center: NSPoint(x: 15.2, y: 14.3), radius: 2.5)
                outerSpark.fill()
            } else {
                // Clean outlined cat + subtle sparkle when disabled
                cat.lineWidth = 1.35
                cat.lineJoinStyle = .round
                cat.stroke()

                let outerSpark = sparklePath(center: NSPoint(x: 15.2, y: 14.3), radius: 2.2)
                outerSpark.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
