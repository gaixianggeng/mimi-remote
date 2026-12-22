// macOS · 不透明的 sRGB PNG，圆角由系统绘制。
import AppKit
import ImageIO

let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let output = URL(fileURLWithPath: CommandLine.arguments[1])
for mode in ["light", "dark"] {
    let input = source.appendingPathComponent("B-Loop-\(mode).svg")
    let target = output.appendingPathComponent("\(mode).png")
    guard let image = NSImage(contentsOf: input),
          image.size == NSSize(width: 1024, height: 1024),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let bitmap = CGContext(
              data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
          ) else {
        fputs("无法读取 1024 × 1024 的图标母版 \(mode)\n", stderr)
        exit(1)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: NSRect(origin: .zero, size: image.size))
    NSGraphicsContext.restoreGraphicsState()
    guard let raster = bitmap.makeImage(),
          let png = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) else {
        exit(1)
    }
    CGImageDestinationAddImage(png, raster, nil)
    guard CGImageDestinationFinalize(png) else { exit(1) }
}
