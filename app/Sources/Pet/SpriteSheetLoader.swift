import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Loads sprite packs from user Application Support or bundled Resources/Packs,
/// slices `sheet.png` into `[CGImage]`, releases the full sheet immediately,
/// and falls back to a procedural 12-frame vector placeholder pack when assets are absent.
enum SpriteSheetLoader {
    /// Discovers available pack IDs from user and bundle directories.
    static func availablePackIDs() -> [String] {
        var ids = Set<String>()
        for root in searchRootURLs() {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let sheetURL = entry.appendingPathComponent("sheet.png")
                let manifestURL = entry.appendingPathComponent("manifest.json")
                if FileManager.default.fileExists(atPath: sheetURL.path),
                   FileManager.default.fileExists(atPath: manifestURL.path) {
                    ids.insert(entry.lastPathComponent)
                }
            }
        }
        return ids.sorted()
    }

    /// Loads the requested pack ID or falls back to the built-in procedural placeholder pack.
    static func loadPack(id: String) -> SpritePack {
        for root in searchRootURLs() {
            let packDir = root.appendingPathComponent(id, isDirectory: true)
            if let loaded = loadPackFromDirectory(id: id, directory: packDir) {
                return loaded
            }
        }
        return makePlaceholderPack(id: id)
    }

    private static func searchRootURLs() -> [URL] {
        var urls: [URL] = []
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            urls.append(appSupport.appendingPathComponent("GemiProxy/Packs", isDirectory: true))
        }
        if let resourceURL = Bundle.main.resourceURL {
            urls.append(resourceURL.appendingPathComponent("Packs", isDirectory: true))
        }
        return urls
    }

    private static func loadPackFromDirectory(id: String, directory: URL) -> SpritePack? {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let sheetURL = directory.appendingPathComponent("sheet.png")

        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: sheetURL.path),
              let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(SpriteManifest.self, from: manifestData),
              manifest.columns > 0,
              manifest.rows > 0 else {
            return nil
        }

        // Decode and slice inside autoreleasepool so the full source CGImage is freed immediately.
        let slicedFrames: [CGImage]? = autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(sheetURL as CFURL, nil),
                  let fullSheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            return slice(sheet: fullSheet, columns: manifest.columns, rows: manifest.rows)
        }

        guard let frames = slicedFrames, !frames.isEmpty else {
            return nil
        }

        return SpritePack(
            id: id,
            manifest: manifest,
            frames: frames,
            isPlaceholder: false
        )
    }

    private static func slice(sheet: CGImage, columns: Int, rows: Int) -> [CGImage] {
        let cellW = sheet.width / columns
        let cellH = sheet.height / rows
        guard cellW > 0, cellH > 0 else { return [] }

        var result: [CGImage] = []
        result.reserveCapacity(columns * rows)

        // CGImage.cropping uses top-left origin in pixel space.
        for row in 0..<rows {
            for col in 0..<columns {
                let rect = CGRect(x: col * cellW, y: row * cellH, width: cellW, height: cellH)
                if let cropped = sheet.cropping(to: rect) {
                    result.append(cropped)
                }
            }
        }
        return result
    }

    // MARK: - Procedural Vector Placeholder Pack (12 frames, 320x320 px)

    /// Generates a cohesive 12-frame transparent cat-pet placeholder pack inspired by StatusIcon.swift,
    /// allowing full UI, interaction, and state-machine verification before final artwork arrives.
    private static func makePlaceholderPack(id: String) -> SpritePack {
        let manifest = SpriteManifest.defaultManifest(
            name: "PlaceholderPet",
            displayName: "内置星光占位形象"
        )
        let size = 320
        var frames: [CGImage] = []
        frames.reserveCapacity(12)

        for index in 0..<12 {
            if let img = renderPlaceholderFrame(index: index, pixelSize: size) {
                frames.append(img)
            }
        }

        return SpritePack(
            id: id,
            manifest: manifest,
            frames: frames,
            isPlaceholder: true
        )
    }

    private enum Expression {
        case calm
        case blink
        case curious
        case alert
        case cheering
        case thinking
        case working
    }

    private static func renderPlaceholderFrame(index: Int, pixelSize: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let s = CGFloat(pixelSize)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

        // Per-frame animation offsets and mood styling (matches manifest 4x3 layout)
        let expression: Expression
        let bobY: CGFloat
        let tiltAngle: CGFloat
        let accentColor: CGColor
        let bodyColor: CGColor
        let sparkleScale: CGFloat

        switch index {
        case 0: // idle frame 0 / doze base
            expression = .calm; bobY = 0; tiltAngle = 0
            accentColor = CGColor(red: 0.42, green: 0.62, blue: 0.98, alpha: 1)
            bodyColor = CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1)
            sparkleScale = 1.0
        case 1: // idle frame 1 / doze blink
            expression = .blink; bobY = -2; tiltAngle = -0.02
            accentColor = CGColor(red: 0.42, green: 0.62, blue: 0.98, alpha: 1)
            bodyColor = CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1)
            sparkleScale = 0.88
        case 2: // idle frame 2
            expression = .calm; bobY = 4; tiltAngle = 0.02
            accentColor = CGColor(red: 0.48, green: 0.67, blue: 1.0, alpha: 1)
            bodyColor = CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1)
            sparkleScale = 1.08
        case 3: // idle frame 3
            expression = .curious; bobY = 2; tiltAngle = 0.04
            accentColor = CGColor(red: 0.42, green: 0.62, blue: 0.98, alpha: 1)
            bodyColor = CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1)
            sparkleScale = 0.95
        case 4: // alert frame 0
            expression = .alert; bobY = 6; tiltAngle = -0.06
            accentColor = CGColor(red: 0.98, green: 0.36, blue: 0.32, alpha: 1)
            bodyColor = CGColor(red: 1.0, green: 0.97, blue: 0.96, alpha: 1)
            sparkleScale = 1.15
        case 5: // alert frame 1
            expression = .alert; bobY = 10; tiltAngle = 0.06
            accentColor = CGColor(red: 1.0, green: 0.52, blue: 0.22, alpha: 1)
            bodyColor = CGColor(red: 1.0, green: 0.97, blue: 0.96, alpha: 1)
            sparkleScale = 1.25
        case 6: // cheering frame 0
            expression = .cheering; bobY = 12; tiltAngle = -0.05
            accentColor = CGColor(red: 0.99, green: 0.76, blue: 0.20, alpha: 1)
            bodyColor = CGColor(red: 1.0, green: 0.99, blue: 0.95, alpha: 1)
            sparkleScale = 1.28
        case 7: // alert frame 2
            expression = .alert; bobY = 4; tiltAngle = 0.0
            accentColor = CGColor(red: 0.98, green: 0.36, blue: 0.32, alpha: 1)
            bodyColor = CGColor(red: 1.0, green: 0.97, blue: 0.96, alpha: 1)
            sparkleScale = 1.05
        case 8: // thinking frame 0
            expression = .thinking; bobY = 3; tiltAngle = -0.05
            accentColor = CGColor(red: 0.58, green: 0.45, blue: 0.98, alpha: 1)
            bodyColor = CGColor(red: 0.98, green: 0.97, blue: 1.0, alpha: 1)
            sparkleScale = 1.0
        case 9: // thinking frame 1 / working frame 0
            expression = .working; bobY = 5; tiltAngle = 0.04
            accentColor = CGColor(red: 0.22, green: 0.78, blue: 0.72, alpha: 1)
            bodyColor = CGColor(red: 0.96, green: 1.0, blue: 0.99, alpha: 1)
            sparkleScale = 1.16
        case 10: // working frame 1
            expression = .working; bobY = -2; tiltAngle = -0.04
            accentColor = CGColor(red: 0.16, green: 0.72, blue: 0.88, alpha: 1)
            bodyColor = CGColor(red: 0.96, green: 1.0, blue: 0.99, alpha: 1)
            sparkleScale = 1.22
        default: // 11: cheering frame 1
            expression = .cheering; bobY = 16; tiltAngle = 0.05
            accentColor = CGColor(red: 0.99, green: 0.68, blue: 0.28, alpha: 1)
            bodyColor = CGColor(red: 1.0, green: 0.99, blue: 0.95, alpha: 1)
            sparkleScale = 1.35
        }

        // Soft ground shadow (anchored near bottom center)
        let shadowScale = max(0.75, 1.0 - bobY * 0.012)
        let shadowW = 136 * shadowScale
        let shadowH = 22 * shadowScale
        ctx.setFillColor(CGColor(red: 0.10, green: 0.13, blue: 0.22, alpha: 0.16))
        ctx.fillEllipse(in: CGRect(x: (s - shadowW) * 0.5, y: 20, width: shadowW, height: shadowH))

        // Transform for character body (bob + gentle head tilt)
        ctx.saveGState()
        ctx.translateBy(x: s * 0.5, y: s * 0.48 + bobY)
        ctx.rotate(by: tiltAngle)

        // Subtle colored halo behind head
        ctx.setFillColor(accentColor.copy(alpha: 0.16) ?? accentColor)
        ctx.fillEllipse(in: CGRect(x: -102, y: -90, width: 204, height: 188))

        // Cat silhouette path (centered at origin)
        let catPath = makeCatHeadPath()
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4),
            blur: 10,
            color: CGColor(red: 0.12, green: 0.16, blue: 0.28, alpha: 0.18)
        )
        ctx.addPath(catPath)
        ctx.setFillColor(bodyColor)
        ctx.fillPath()
        ctx.restoreGState()

        // Outline
        ctx.addPath(catPath)
        ctx.setStrokeColor(CGColor(red: 0.22, green: 0.25, blue: 0.34, alpha: 0.92))
        ctx.setLineWidth(6.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // Inner ears
        drawInnerEar(in: ctx, left: true, color: accentColor.copy(alpha: 0.34) ?? accentColor)
        drawInnerEar(in: ctx, left: false, color: accentColor.copy(alpha: 0.34) ?? accentColor)

        // Forehead Gemini sparkle mark
        let foreheadSpark = makeSparklePath(center: CGPoint(x: 0, y: 36), radius: 13 * sparkleScale)
        ctx.addPath(foreheadSpark)
        ctx.setFillColor(accentColor)
        ctx.fillPath()

        // Rosy cheeks
        ctx.setFillColor(CGColor(red: 1.0, green: 0.56, blue: 0.64, alpha: 0.38))
        ctx.fillEllipse(in: CGRect(x: -66, y: -32, width: 26, height: 15))
        ctx.fillEllipse(in: CGRect(x: 40, y: -32, width: 26, height: 15))

        // Eyes and mouth by expression
        drawFace(in: ctx, expression: expression, accentColor: accentColor)

        // Floating top-right sparkle / indicator
        let outerSparkCenter = CGPoint(x: 84, y: 74)
        let outerSpark = makeSparklePath(center: outerSparkCenter, radius: 16 * sparkleScale)
        ctx.addPath(outerSpark)
        ctx.setFillColor(accentColor)
        ctx.fillPath()

        if expression == .alert {
            // Exclamation badge at top-left
            ctx.setFillColor(accentColor)
            ctx.fillEllipse(in: CGRect(x: -102, y: 58, width: 34, height: 34))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: -88, y: 72, width: 6, height: 13))
            ctx.fillEllipse(in: CGRect(x: -88, y: 63, width: 6, height: 6))
        } else if expression == .thinking {
            // Small thought dots
            ctx.setFillColor(accentColor.copy(alpha: 0.8) ?? accentColor)
            ctx.fillEllipse(in: CGRect(x: -94, y: 52, width: 10, height: 10))
            ctx.fillEllipse(in: CGRect(x: -108, y: 68, width: 16, height: 16))
        } else if expression == .cheering {
            let leftSpark = makeSparklePath(center: CGPoint(x: -86, y: 68), radius: 13 * sparkleScale)
            ctx.addPath(leftSpark)
            ctx.setFillColor(accentColor)
            ctx.fillPath()
        }

        ctx.restoreGState()
        return ctx.makeImage()
    }

    private static func makeCatHeadPath() -> CGPath {
        let p = CGMutablePath()
        // Origin at (0, 0), roughly -88..+88 X, -78..+92 Y
        p.move(to: CGPoint(x: -84, y: -4))
        // Left ear
        p.addLine(to: CGPoint(x: -74, y: 86))
        p.addQuadCurve(to: CGPoint(x: -24, y: 58), control: CGPoint(x: -54, y: 84))
        // Top crown
        p.addQuadCurve(to: CGPoint(x: 24, y: 58), control: CGPoint(x: 0, y: 66))
        // Right ear
        p.addQuadCurve(to: CGPoint(x: 74, y: 86), control: CGPoint(x: 54, y: 84))
        p.addLine(to: CGPoint(x: 84, y: -4))
        // Right cheek -> chin -> left cheek
        p.addCurve(
            to: CGPoint(x: 0, y: -78),
            control1: CGPoint(x: 86, y: -52),
            control2: CGPoint(x: 48, y: -78)
        )
        p.addCurve(
            to: CGPoint(x: -84, y: -4),
            control1: CGPoint(x: -48, y: -78),
            control2: CGPoint(x: -86, y: -52)
        )
        p.closeSubpath()
        return p
    }

    private static func drawInnerEar(in ctx: CGContext, left: Bool, color: CGColor) {
        let sign: CGFloat = left ? -1 : 1
        let ear = CGMutablePath()
        ear.move(to: CGPoint(x: sign * 64, y: 24))
        ear.addLine(to: CGPoint(x: sign * 62, y: 68))
        ear.addLine(to: CGPoint(x: sign * 35, y: 48))
        ear.closeSubpath()
        ctx.addPath(ear)
        ctx.setFillColor(color)
        ctx.fillPath()
    }

    private static func drawFace(in ctx: CGContext, expression: Expression, accentColor: CGColor) {
        let ink = CGColor(red: 0.20, green: 0.23, blue: 0.32, alpha: 1.0)
        ctx.setStrokeColor(ink)
        ctx.setFillColor(ink)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch expression {
        case .blink:
            // Soft closed-eye arcs
            ctx.setLineWidth(5.5)
            for sign: CGFloat in [-1, 1] {
                ctx.move(to: CGPoint(x: sign * 46, y: -4))
                ctx.addQuadCurve(to: CGPoint(x: sign * 22, y: -4), control: CGPoint(x: sign * 34, y: -12))
                ctx.strokePath()
            }
        case .cheering:
            // Happy ^ ^ eyes
            ctx.setLineWidth(6.0)
            for sign: CGFloat in [-1, 1] {
                ctx.move(to: CGPoint(x: sign * 46, y: -8))
                ctx.addQuadCurve(to: CGPoint(x: sign * 22, y: -8), control: CGPoint(x: sign * 34, y: 8))
                ctx.strokePath()
            }
        case .alert:
            // Wide startled eyes
            for sign: CGFloat in [-1, 1] {
                ctx.setFillColor(ink)
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 12, y: -16, width: 24, height: 26))
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 5, y: -4, width: 9, height: 9))
            }
        case .working:
            // Focused eyes with bright accent highlights
            for sign: CGFloat in [-1, 1] {
                ctx.setFillColor(ink)
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 10, y: -14, width: 20, height: 22))
                ctx.setFillColor(accentColor)
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 4, y: -5, width: 8, height: 8))
            }
        case .thinking:
            // Looking slightly upward
            for sign: CGFloat in [-1, 1] {
                ctx.setFillColor(ink)
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 9, y: -10, width: 18, height: 20))
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 3, y: 1, width: 6, height: 6))
            }
        case .calm, .curious:
            let yOffset: CGFloat = expression == .curious ? 2 : 0
            for sign: CGFloat in [-1, 1] {
                ctx.setFillColor(ink)
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 9, y: -14 + yOffset, width: 18, height: 21))
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: sign * 34 - 4, y: -4 + yOffset, width: 7, height: 7))
            }
        }

        // Cute cat "w" mouth (or surprised "o" in alert)
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(4.5)
        if expression == .alert {
            ctx.strokeEllipse(in: CGRect(x: -7, y: -44, width: 14, height: 14))
        } else {
            ctx.move(to: CGPoint(x: -14, y: -32))
            ctx.addQuadCurve(to: CGPoint(x: 0, y: -34), control: CGPoint(x: -7, y: -42))
            ctx.addQuadCurve(to: CGPoint(x: 14, y: -32), control: CGPoint(x: 7, y: -42))
            ctx.strokePath()
        }
    }

    private static func makeSparklePath(center: CGPoint, radius r: CGFloat) -> CGPath {
        let k = r * 0.24
        let p = CGMutablePath()
        p.move(to: CGPoint(x: center.x, y: center.y + r))
        p.addCurve(
            to: CGPoint(x: center.x + r, y: center.y),
            control1: CGPoint(x: center.x + k, y: center.y + k),
            control2: CGPoint(x: center.x + k, y: center.y + k)
        )
        p.addCurve(
            to: CGPoint(x: center.x, y: center.y - r),
            control1: CGPoint(x: center.x + k, y: center.y - k),
            control2: CGPoint(x: center.x + k, y: center.y - k)
        )
        p.addCurve(
            to: CGPoint(x: center.x - r, y: center.y),
            control1: CGPoint(x: center.x - k, y: center.y - k),
            control2: CGPoint(x: center.x - k, y: center.y - k)
        )
        p.addCurve(
            to: CGPoint(x: center.x, y: center.y + r),
            control1: CGPoint(x: center.x - k, y: center.y + k),
            control2: CGPoint(x: center.x - k, y: center.y + k)
        )
        p.closeSubpath()
        return p
    }
}
