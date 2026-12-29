#!/usr/bin/env python3
"""
GemiProxy Desktop Pet Sprite Sheet Preprocessor.

Converts a raw 4x3 sprite sheet into a normalized, baseline-aligned, transparent
1280x960 `sheet.png` (< 500 KB) + `manifest.json` ready for `app/Resources/Packs/<Pack>/`.

Zero-dependency on macOS:
  - Uses Pillow when installed (`--bg-mode flood|rembg|alpha`), OR
  - Automatically falls back to an embedded native macOS Swift (CoreGraphics + ImageIO)
    engine when Pillow is not installed (`--bg-mode flood|alpha`).

Usage:
  python3 scripts/prepare_sprite_sheet.py raw_sheet.jpg -o app/Resources/Packs/Catgirl --preview-dir /tmp/pet_previews
"""

from __future__ import annotations

import argparse
import json
import math
import platform
import shutil
import subprocess
import sys
import tempfile
from collections import deque
from pathlib import Path
from typing import Dict, List, Optional, Tuple

try:
    from PIL import Image
    HAS_PILLOW = True
except ImportError:
    HAS_PILLOW = False


DEFAULT_STATES = {
    "idle": {"frames": [0, 1, 2, 3], "fps": 3, "loop": True},
    "doze": {
        "frames": [0],
        "fps": 1,
        "loop": True,
        "blinkFrames": [1],
        "blinkIntervalRange": [5.0, 9.0],
    },
    "thinking": {"frames": [8, 9], "fps": 5, "loop": True},
    "working": {"frames": [9, 10], "fps": 8, "loop": True},
    "alert": {"frames": [4, 5, 7], "fps": 6, "loop": True},
    "cheering": {"frames": [6, 11], "fps": 6, "loop": False, "nextState": "idle"},
}


SWIFT_NATIVE_PROCESSOR = r'''
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Config: Decodable {
    let inputPath: String
    let sheetOutputPath: String
    let previewDir: String?
    let columns: Int
    let rows: Int
    let frameSize: Int
    let insetRatio: Double
    let topCropRatio: Double
    let bgMode: String
    let tolerance: Double
    let marginRatio: Double
    let maxKB: Int
    let states: [String: StateSpec]
}

struct StateSpec: Decodable {
    let frames: [Int]
    let fps: Double
}

struct RGBAImage {
    let width: Int
    let height: Int
    var pixels: [UInt8] // RGBA non-premultiplied, 4 bytes/pixel
}

func loadRGBA(from path: String) -> RGBAImage? {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return nil
    }
    return cgImageToRGBA(cg)
}

func cgImageToRGBA(_ cg: CGImage) -> RGBAImage? {
    let w = cg.width
    let h = cg.height
    var data = [UInt8](repeating: 0, count: w * h * 4)
    let ok = data.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress,
              let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard ok else { return nil }
    // Un-premultiply for accurate RGB flood-fill distance checks
    for i in stride(from: 0, to: data.count, by: 4) {
        let a = Int(data[i + 3])
        if a > 0 && a < 255 {
            data[i]     = UInt8(min(255, Int(data[i])     * 255 / a))
            data[i + 1] = UInt8(min(255, Int(data[i + 1]) * 255 / a))
            data[i + 2] = UInt8(min(255, Int(data[i + 2]) * 255 / a))
        }
    }
    return RGBAImage(width: w, height: h, pixels: data)
}

func rgbaToCGImage(_ img: RGBAImage) -> CGImage? {
    var premul = img.pixels
    for i in stride(from: 0, to: premul.count, by: 4) {
        let a = Int(premul[i + 3])
        if a < 255 {
            premul[i]     = UInt8((Int(premul[i])     * a + 127) / 255)
            premul[i + 1] = UInt8((Int(premul[i + 1]) * a + 127) / 255)
            premul[i + 2] = UInt8((Int(premul[i + 2]) * a + 127) / 255)
        }
    }
    let providerData = Data(premul)
    guard let provider = CGDataProvider(data: providerData as CFData) else { return nil }
    return CGImage(
        width: img.width,
        height: img.height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: img.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )
}

func cropRGBA(_ img: RGBAImage, x: Int, y: Int, w: Int, h: Int) -> RGBAImage {
    let x0 = max(0, min(img.width - 1, x))
    let y0 = max(0, min(img.height - 1, y))
    let cw = max(1, min(img.width - x0, w))
    let ch = max(1, min(img.height - y0, h))
    var out = [UInt8](repeating: 0, count: cw * ch * 4)
    for row in 0..<ch {
        let srcOff = ((y0 + row) * img.width + x0) * 4
        let dstOff = (row * cw) * 4
        out[dstOff..<(dstOff + cw * 4)] = img.pixels[srcOff..<(srcOff + cw * 4)]
    }
    return RGBAImage(width: cw, height: ch, pixels: out)
}

@inline(__always)
func colorDist(_ r1: Int, _ g1: Int, _ b1: Int, _ r2: Int, _ g2: Int, _ b2: Int) -> Double {
    let dr = Double(r1 - r2)
    let dg = Double(g1 - g2)
    let db = Double(b1 - b2)
    return (dr * dr + dg * dg + db * db).squareRoot()
}

func removeBackgroundFloodFill(_ img: RGBAImage, tolerance: Double) -> RGBAImage {
    var out = img
    let w = img.width
    let h = img.height

    let sampleCoords = [
        (0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1),
        (w / 2, 0), (w / 2, h - 1)
    ]
    var sr = 0, sg = 0, sb = 0, sc = 0
    for (sx, sy) in sampleCoords {
        let off = (sy * w + sx) * 4
        if out.pixels[off + 3] > 200 {
            sr += Int(out.pixels[off])
            sg += Int(out.pixels[off + 1])
            sb += Int(out.pixels[off + 2])
            sc += 1
        }
    }
    guard sc > 0 else { return out }
    let bgR = sr / sc, bgG = sg / sc, bgB = sb / sc

    var visited = [UInt8](repeating: 0, count: w * h)
    var removed = [UInt8](repeating: 0, count: w * h)
    var queue: [Int] = []
    queue.reserveCapacity(w * h / 2)
    var head = 0

    func trySeed(_ x: Int, _ y: Int) {
        let idx = y * w + x
        if visited[idx] != 0 { return }
        let off = idx * 4
        let a = out.pixels[off + 3]
        if a == 0 || colorDist(Int(out.pixels[off]), Int(out.pixels[off + 1]), Int(out.pixels[off + 2]), bgR, bgG, bgB) <= tolerance {
            visited[idx] = 1
            queue.append(idx)
        }
    }

    for x in 0..<w { trySeed(x, 0); trySeed(x, h - 1) }
    for y in 0..<h { trySeed(0, y); trySeed(w - 1, y) }

    while head < queue.count {
        let cidx = queue[head]
        head += 1
        removed[cidx] = 1
        let coff = cidx * 4
        out.pixels[coff] = 0
        out.pixels[coff + 1] = 0
        out.pixels[coff + 2] = 0
        out.pixels[coff + 3] = 0

        let cx = cidx % w
        let cy = cidx / w

        if cx > 0     { trySeed(cx - 1, cy) }
        if cx + 1 < w { trySeed(cx + 1, cy) }
        if cy > 0     { trySeed(cx, cy - 1) }
        if cy + 1 < h { trySeed(cx, cy + 1) }
    }

    // Soft 1px edge defringe against bright white halo
    let softTol = tolerance * 1.9
    if w > 2 && h > 2 {
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let idx = y * w + x
                if removed[idx] != 0 { continue }
                let off = idx * 4
                let a = Int(out.pixels[off + 3])
                if a == 0 { continue }
                let touches = removed[idx - 1] != 0 || removed[idx + 1] != 0
                    || removed[idx - w] != 0 || removed[idx + w] != 0
                if !touches { continue }
                let d = colorDist(Int(out.pixels[off]), Int(out.pixels[off + 1]), Int(out.pixels[off + 2]), bgR, bgG, bgB)
                if d < softTol {
                    let denom = max(1.0, softTol - tolerance * 0.6)
                    let factor = max(0.0, min(1.0, (d - tolerance * 0.6) / denom))
                    out.pixels[off + 3] = UInt8(min(255, max(0, Int((Double(a) * factor).rounded()))))
                }
            }
        }
    }

    return out
}

func alphaBBox(_ img: RGBAImage, threshold: UInt8 = 16) -> (x: Int, y: Int, w: Int, h: Int)? {
    var minX = img.width, minY = img.height, maxX = -1, maxY = -1
    for y in 0..<img.height {
        for x in 0..<img.width {
            if img.pixels[(y * img.width + x) * 4 + 3] > threshold {
                if x < minX { minX = x }
                if y < minY { minY = y }
                if x > maxX { maxX = x }
                if y > maxY { maxY = y }
            }
        }
    }
    guard maxX >= minX && maxY >= minY else { return nil }
    return (minX, minY, maxX - minX + 1, maxY - minY + 1)
}

func renderFrameCanvas(_ croppedCG: CGImage?, targetSize: Int, scale: Double, bottomMargin: Int) -> CGImage? {
    guard let ctx = CGContext(
        data: nil,
        width: targetSize,
        height: targetSize,
        bitsPerComponent: 8,
        bytesPerRow: targetSize * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: targetSize, height: targetSize))

    if let cg = croppedCG {
        let newW = max(1.0, (Double(cg.width) * scale).rounded())
        let newH = max(1.0, (Double(cg.height) * scale).rounded())
        // CoreGraphics origin is bottom-left: y = bottomMargin anchors feet cleanly!
        let drawX = ((Double(targetSize) - newW) * 0.5).rounded()
        let drawY = Double(bottomMargin)
        ctx.draw(cg, in: CGRect(x: drawX, y: drawY, width: newW, height: newH))
    }
    return ctx.makeImage()
}

func composeSheet(_ frames: [CGImage], columns: Int, rows: Int, frameSize: Int) -> CGImage? {
    let sheetW = columns * frameSize
    let sheetH = rows * frameSize
    guard let ctx = CGContext(
        data: nil,
        width: sheetW,
        height: sheetH,
        bitsPerComponent: 8,
        bytesPerRow: sheetW * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.clear(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

    for (idx, frame) in frames.enumerated() {
        let r = idx / columns
        let c = idx % columns
        // Convert top-down row index to CoreGraphics bottom-up Y
        let x = c * frameSize
        let y = (rows - 1 - r) * frameSize
        ctx.draw(frame, in: CGRect(x: x, y: y, width: frameSize, height: frameSize))
    }
    return ctx.makeImage()
}

func writePNG(_ image: CGImage, to path: String) -> Bool {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

func writePreviewGIF(_ frames: [CGImage], fps: Double, to path: String) {
    guard !frames.isEmpty else { return }
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else {
        return
    }
    let gifProps: [CFString: Any] = [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
    ]
    CGImageDestinationSetProperties(dest, gifProps as CFDictionary)
    let delay = 1.0 / max(1.0, fps)
    let frameProps: [CFString: Any] = [
        kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFDelayTime: delay,
            kCGImagePropertyGIFUnclampedDelayTime: delay
        ]
    ]
    for frame in frames {
        CGImageDestinationAddImage(dest, frame, frameProps as CFDictionary)
    }
    _ = CGImageDestinationFinalize(dest)
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Missing config JSON path\n", stderr)
    exit(1)
}
let cfgData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let cfg = try JSONDecoder().decode(Config.self, from: cfgData)

guard let raw = loadRGBA(from: cfg.inputPath) else {
    fputs("Failed to load input image: \(cfg.inputPath)\n", stderr)
    exit(1)
}

let cellW = Double(raw.width) / Double(cfg.columns)
let cellH = Double(raw.height) / Double(cfg.rows)

var croppedCGs: [CGImage?] = []
var maxW = 1
var maxH = 1

for r in 0..<cfg.rows {
    for c in 0..<cfg.columns {
        let x0 = Int((Double(c) * cellW + cellW * cfg.insetRatio).rounded())
        let y0 = Int((Double(r) * cellH + cellH * (cfg.insetRatio + cfg.topCropRatio)).rounded())
        let x1 = Int((Double(c + 1) * cellW - cellW * cfg.insetRatio).rounded())
        let y1 = Int((Double(r + 1) * cellH - cellH * cfg.insetRatio).rounded())
        var cell = cropRGBA(raw, x: x0, y: y0, w: max(1, x1 - x0), h: max(1, y1 - y0))
        if cfg.bgMode == "flood" {
            cell = removeBackgroundFloodFill(cell, tolerance: cfg.tolerance)
        }
        if let bbox = alphaBBox(cell) {
            let tight = cropRGBA(cell, x: bbox.x, y: bbox.y, w: bbox.w, h: bbox.h)
            maxW = max(maxW, tight.width)
            maxH = max(maxH, tight.height)
            croppedCGs.append(rgbaToCGImage(tight))
        } else {
            croppedCGs.append(nil)
        }
    }
}

let usable = Double(cfg.frameSize) * (1.0 - 2.0 * cfg.marginRatio)
let scale = min(usable / Double(maxW), usable / Double(maxH))
let bottomMargin = Int((Double(cfg.frameSize) * cfg.marginRatio).rounded())

var normalizedFrames: [CGImage] = []
for cg in croppedCGs {
    if let frame = renderFrameCanvas(cg, targetSize: cfg.frameSize, scale: scale, bottomMargin: bottomMargin) {
        normalizedFrames.append(frame)
    }
}

guard let sheet = composeSheet(normalizedFrames, columns: cfg.columns, rows: cfg.rows, frameSize: cfg.frameSize),
      writePNG(sheet, to: cfg.sheetOutputPath) else {
    fputs("Failed to write sheet PNG\n", stderr)
    exit(1)
}

func fileSizeBytes(_ path: String) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
}

func posterizeRGBA(_ img: RGBAImage, step: Int) -> RGBAImage {
    var out = img
    let half = step / 2
    for i in stride(from: 0, to: out.pixels.count, by: 4) {
        let a = Int(out.pixels[i + 3])
        if a == 0 {
            out.pixels[i] = 0
            out.pixels[i + 1] = 0
            out.pixels[i + 2] = 0
            continue
        }
        for c in 0..<3 {
            let v = Int(out.pixels[i + c])
            let q = min(255, ((v + half) / step) * step)
            out.pixels[i + c] = UInt8(q)
        }
        if a < 255 {
            let qa = min(255, ((a + half) / step) * step)
            out.pixels[i + 3] = UInt8(qa)
        }
    }
    return out
}

let budgetBytes = cfg.maxKB * 1024
if fileSizeBytes(cfg.sheetOutputPath) > budgetBytes, let sheetRGBA = cgImageToRGBA(sheet) {
    for step in [8, 12, 16, 24] {
        let q = posterizeRGBA(sheetRGBA, step: step)
        if let qCG = rgbaToCGImage(q), writePNG(qCG, to: cfg.sheetOutputPath) {
            if fileSizeBytes(cfg.sheetOutputPath) <= budgetBytes {
                break
            }
        }
    }
}

if let previewDir = cfg.previewDir {
    try? FileManager.default.createDirectory(atPath: previewDir, withIntermediateDirectories: true)
    for (name, spec) in cfg.states {
        let stateFrames = spec.frames.compactMap { idx -> CGImage? in
            (0..<normalizedFrames.count).contains(idx) ? normalizedFrames[idx] : nil
        }
        writePreviewGIF(stateFrames, fps: spec.fps, to: "\(previewDir)/\(name).gif")
    }
}
'''


def optimize_png_external(output_path: Path, max_kb: int) -> int:
    size_bytes = output_path.stat().st_size
    pngquant = shutil.which("pngquant")
    if pngquant and size_bytes > max_kb * 1024:
        subprocess.run(
            [pngquant, "--force", "--quality=75-95", "--speed", "1", "--output", str(output_path), str(output_path)],
            check=False,
        )
        size_bytes = output_path.stat().st_size

    oxipng = shutil.which("oxipng")
    if oxipng:
        subprocess.run([oxipng, "-o", "4", "--strip", "safe", str(output_path)], check=False)
        size_bytes = output_path.stat().st_size

    return size_bytes


def run_pillow_pipeline(args: argparse.Namespace) -> Tuple[int, int, int]:
    def color_distance(c1: Tuple[int, int, int], c2: Tuple[int, int, int]) -> float:
        return math.sqrt((c1[0] - c2[0]) ** 2 + (c1[1] - c2[1]) ** 2 + (c1[2] - c2[2]) ** 2)

    def remove_bg_floodfill(cell: "Image.Image", tolerance: float) -> "Image.Image":
        rgba = cell.convert("RGBA")
        w, h = rgba.size
        px = rgba.load()
        corners = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1), (w // 2, 0), (w // 2, h - 1)]
        samples = [px[x, y][:3] for x, y in corners if px[x, y][3] > 200]
        if not samples:
            return rgba
        bg = (
            sum(s[0] for s in samples) // len(samples),
            sum(s[1] for s in samples) // len(samples),
            sum(s[2] for s in samples) // len(samples),
        )
        visited = bytearray(w * h)
        removed = bytearray(w * h)
        q: deque[Tuple[int, int]] = deque()

        def try_seed(x: int, y: int) -> None:
            idx = y * w + x
            if visited[idx]:
                return
            r, g, b, a = px[x, y]
            if a == 0 or color_distance((r, g, b), bg) <= tolerance:
                visited[idx] = 1
                q.append((x, y))

        for x in range(w):
            try_seed(x, 0)
            try_seed(x, h - 1)
        for y in range(h):
            try_seed(0, y)
            try_seed(w - 1, y)

        while q:
            cx, cy = q.popleft()
            removed[cy * w + cx] = 1
            px[cx, cy] = (0, 0, 0, 0)
            for nx, ny in ((cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)):
                if 0 <= nx < w and 0 <= ny < h and not visited[ny * w + nx]:
                    r, g, b, a = px[nx, ny]
                    if a == 0 or color_distance((r, g, b), bg) <= tolerance:
                        visited[ny * w + nx] = 1
                        q.append((nx, ny))

        soft_tol = tolerance * 1.9
        for y in range(1, h - 1):
            row_off = y * w
            for x in range(1, w - 1):
                if removed[row_off + x]:
                    continue
                r, g, b, a = px[x, y]
                if a == 0:
                    continue
                if (
                    removed[row_off + x - 1]
                    or removed[row_off + x + 1]
                    or removed[(y - 1) * w + x]
                    or removed[(y + 1) * w + x]
                ):
                    dist = color_distance((r, g, b), bg)
                    if dist < soft_tol:
                        factor = max(0.0, min(1.0, (dist - tolerance * 0.6) / max(1.0, soft_tol - tolerance * 0.6)))
                        px[x, y] = (r, g, b, int(round(a * factor)))
        return rgba

    raw_img = Image.open(args.input).convert("RGBA")
    w, h = raw_img.size
    cell_w = w / args.columns
    cell_h = h / args.rows

    crops: List[Optional["Image.Image"]] = []
    max_w, max_h = 1, 1

    for r in range(args.rows):
        for c in range(args.columns):
            box = (
                int(round(c * cell_w + cell_w * args.inset_ratio)),
                int(round(r * cell_h + cell_h * (args.inset_ratio + args.top_crop_ratio))),
                int(round((c + 1) * cell_w - cell_w * args.inset_ratio)),
                int(round((r + 1) * cell_h - cell_h * args.inset_ratio)),
            )
            cell = raw_img.crop(box).convert("RGBA")
            if args.bg_mode == "flood":
                cell = remove_bg_floodfill(cell, args.tolerance)
            elif args.bg_mode == "rembg":
                from rembg import remove  # type: ignore
                cell = remove(cell).convert("RGBA")
            mask = cell.getchannel("A").point(lambda a: 255 if a > 16 else 0)
            bbox = mask.getbbox()
            if bbox:
                tight = cell.crop(bbox)
                max_w = max(max_w, tight.width)
                max_h = max(max_h, tight.height)
                crops.append(tight)
            else:
                crops.append(None)

    usable = args.frame_size * (1.0 - 2.0 * args.margin_ratio)
    scale = min(usable / max_w, usable / max_h)
    bottom_margin = int(round(args.frame_size * args.margin_ratio))

    frames: List["Image.Image"] = []
    for tight in crops:
        canvas = Image.new("RGBA", (args.frame_size, args.frame_size), (0, 0, 0, 0))
        if tight is not None:
            nw = max(1, int(round(tight.width * scale)))
            nh = max(1, int(round(tight.height * scale)))
            resized = tight.resize((nw, nh), Image.Resampling.LANCZOS)
            canvas.alpha_composite(resized, ((args.frame_size - nw) // 2, max(0, args.frame_size - bottom_margin - nh)))
        frames.append(canvas)

    sheet = Image.new("RGBA", (args.columns * args.frame_size, args.rows * args.frame_size), (0, 0, 0, 0))
    for idx, frame in enumerate(frames):
        sheet.alpha_composite(frame, ((idx % args.columns) * args.frame_size, (idx // args.columns) * args.frame_size))

    args.output_dir.mkdir(parents=True, exist_ok=True)
    sheet_path = args.output_dir / "sheet.png"
    sheet.save(sheet_path, format="PNG", optimize=True, compress_level=9)
    size_bytes = optimize_png_external(sheet_path, args.max_kb)
    if size_bytes > args.max_kb * 1024:
        quantized = sheet.quantize(colors=256, method=Image.Quantize.FASTOCTREE, dither=Image.Dither.FLOYDSTEINBERG)
        quantized.save(sheet_path, format="PNG", optimize=True, compress_level=9)
        size_bytes = sheet_path.stat().st_size

    if args.preview_dir is not None:
        args.preview_dir.mkdir(parents=True, exist_ok=True)
        for state_name, spec in DEFAULT_STATES.items():
            sframes = [frames[i] for i in spec["frames"] if 0 <= i < len(frames)]
            if sframes:
                duration_ms = int(round(1000.0 / max(1.0, float(spec["fps"]))))
                sframes[0].save(
                    args.preview_dir / f"{state_name}.gif",
                    save_all=True,
                    append_images=sframes[1:],
                    duration=duration_ms,
                    loop=0,
                    disposal=2,
                    transparency=0,
                )

    return sheet.width, sheet.height, size_bytes


def run_macos_native_pipeline(args: argparse.Namespace) -> Tuple[int, int, int]:
    if args.bg_mode == "rembg":
        sys.stderr.write("Error: --bg-mode rembg requires Pillow + rembg installed.\n")
        sys.exit(1)

    args.output_dir.mkdir(parents=True, exist_ok=True)
    sheet_path = args.output_dir / "sheet.png"

    with tempfile.TemporaryDirectory(prefix="gemiproxy_sprite_") as tmp:
        tmp_path = Path(tmp)
        swift_src = tmp_path / "processor.swift"
        swift_bin = tmp_path / "processor"
        cfg_file = tmp_path / "config.json"

        swift_src.write_text(SWIFT_NATIVE_PROCESSOR, encoding="utf-8")
        cfg_payload = {
            "inputPath": str(args.input.resolve()),
            "sheetOutputPath": str(sheet_path.resolve()),
            "previewDir": str(args.preview_dir.resolve()) if args.preview_dir else None,
            "columns": args.columns,
            "rows": args.rows,
            "frameSize": args.frame_size,
            "insetRatio": args.inset_ratio,
            "topCropRatio": args.top_crop_ratio,
            "bgMode": args.bg_mode,
            "tolerance": args.tolerance,
            "marginRatio": args.margin_ratio,
            "maxKB": args.max_kb,
            "states": {
                k: {"frames": v["frames"], "fps": v["fps"]}
                for k, v in DEFAULT_STATES.items()
            },
        }
        cfg_file.write_text(json.dumps(cfg_payload), encoding="utf-8")

        subprocess.run(
            ["swiftc", "-O", str(swift_src), "-framework", "CoreGraphics", "-framework", "ImageIO", "-framework", "UniformTypeIdentifiers", "-o", str(swift_bin)],
            check=True,
        )
        subprocess.run([str(swift_bin), str(cfg_file)], check=True)

    size_bytes = optimize_png_external(sheet_path, args.max_kb)
    return args.columns * args.frame_size, args.rows * args.frame_size, size_bytes


def write_manifest(args: argparse.Namespace) -> Path:
    manifest = {
        "schemaVersion": 1,
        "name": args.pack_name,
        "displayName": args.display_name,
        "columns": args.columns,
        "rows": args.rows,
        "frameWidth": args.frame_size,
        "frameHeight": args.frame_size,
        "defaultPointSize": args.default_point_size,
        "states": DEFAULT_STATES,
    }
    manifest_path = args.output_dir / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return manifest_path


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Preprocess a raw sprite sheet into a GemiProxy Desktop Pet pack.")
    p.add_argument("input", type=Path, help="Path to raw sprite sheet image (PNG/WebP/JPG)")
    p.add_argument("-o", "--output-dir", type=Path, required=True, help="Target pack directory (writes sheet.png + manifest.json)")
    p.add_argument("--columns", type=int, default=4, help="Grid columns (default: 4)")
    p.add_argument("--rows", type=int, default=3, help="Grid rows (default: 3)")
    p.add_argument("--frame-size", type=int, default=320, help="Output pixel size per square frame (default: 320)")
    p.add_argument("--default-point-size", type=int, default=160, help="Default display point size (default: 160)")
    p.add_argument("--inset-ratio", type=float, default=0.015, help="Per-cell edge inset ratio to strip grid lines (default: 0.015)")
    p.add_argument("--top-crop-ratio", type=float, default=0.0, help="Extra top crop ratio per cell to strip labels (default: 0.0)")
    p.add_argument("--bg-mode", choices=["flood", "rembg", "alpha"], default="flood", help="Background removal strategy (default: flood)")
    p.add_argument("--tolerance", type=float, default=34.0, help="RGB color tolerance for flood-fill mode (default: 34.0)")
    p.add_argument("--margin-ratio", type=float, default=0.08, help="Padding ratio around normalized sprite (default: 0.08)")
    p.add_argument("--pack-name", default="StarCatgirl", help="Internal pack name in manifest.json")
    p.add_argument("--display-name", default="星光猫娘", help="Display name in manifest.json")
    p.add_argument("--max-kb", type=int, default=500, help="Target max PNG size in KB (default: 500)")
    p.add_argument("--preview-dir", type=Path, default=None, help="Optional directory to export per-state preview GIFs")
    return p.parse_args()


def main() -> None:
    args = parse_args()
    if not args.input.is_file():
        sys.stderr.write(f"Error: input file not found: {args.input}\n")
        sys.exit(1)

    if HAS_PILLOW:
        width, height, size_bytes = run_pillow_pipeline(args)
        backend = "Pillow"
    elif platform.system() == "Darwin" and shutil.which("swiftc"):
        width, height, size_bytes = run_macos_native_pipeline(args)
        backend = "macOS CoreGraphics (zero-dependency)"
    else:
        sys.stderr.write("Error: Pillow is not installed and macOS swiftc fallback is unavailable.\n")
        sys.exit(1)

    manifest_path = write_manifest(args)
    sheet_path = args.output_dir / "sheet.png"
    print(f"[{backend}] Wrote {sheet_path} ({width}x{height}, {size_bytes / 1024:.1f} KB)")
    print(f"Wrote {manifest_path}")
    if args.preview_dir is not None:
        print(f"Exported preview GIFs to {args.preview_dir}")


if __name__ == "__main__":
    main()
