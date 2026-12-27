// macOS · 从回环母版导出应用图标、透明字标、托盘模板和 Finder 安装背景。
import AppKit
import ImageIO

let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let output = URL(fileURLWithPath: CommandLine.arguments[1])

func writePNG(_ image: NSImage, width: Int, height: Int, keepsAlpha: Bool, in destination: CGRect? = nil, to target: URL) -> Bool {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let bitmap = CGContext(
              data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: space,
              bitmapInfo: (keepsAlpha
                  ? CGImageAlphaInfo.premultipliedLast
                  : CGImageAlphaInfo.noneSkipLast).rawValue
          ) else {
        return false
    }
    if keepsAlpha {
        bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: destination ?? CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    guard let raster = bitmap.makeImage(),
          let png = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(png, raster, nil)
    return CGImageDestinationFinalize(png)
}

for mode in ["light", "dark"] {
    let input = source.appendingPathComponent("B-Loop-\(mode).svg")
    let target = output.appendingPathComponent("\(mode).png")
    guard let image = NSImage(contentsOf: input),
          image.size == NSSize(width: 1024, height: 1024),
          writePNG(image, width: 1024, height: 1024, keepsAlpha: false, to: target) else {
        fputs("无法生成 1024 × 1024 的图标母版 \(mode)\n", stderr)
        exit(1)
    }
}

let installerInput = source.appendingPathComponent("Mimi-Installer.svg")
guard let installer = NSImage(contentsOf: installerInput),
      installer.size == NSSize(width: 660, height: 400),
      writePNG(installer, width: 660, height: 400, keepsAlpha: false, to: output.appendingPathComponent("dmg-background.png")) else {
    fputs("无法生成 Finder 安装窗口背景\n", stderr)
    exit(1)
}

let menubarInput = source.appendingPathComponent("Mimi-MenuBar.svg")
guard let menubar = NSImage(contentsOf: menubarInput),
      menubar.size == NSSize(width: 25, height: 15) else {
    fputs("无法读取 25 × 15 的菜单栏模板\n", stderr)
    exit(1)
}
for (suffix, scale) in [("", 1), ("@2x", 2), ("@3x", 3)] {
    let target = output.appendingPathComponent("MimiMenuBarIcon\(suffix).png")
    guard writePNG(menubar, width: 25 * scale, height: 15 * scale, keepsAlpha: true, to: target) else {
        fputs("无法生成 \(scale)x 菜单栏模板\n", stderr)
        exit(1)
    }
}

let linuxTrayTarget = output.appendingPathComponent("mimi.png")
guard writePNG(menubar, width: 250, height: 150, keepsAlpha: true, to: linuxTrayTarget) else {
    fputs("无法生成 Linux 托盘回退图标\n", stderr)
    exit(1)
}

// 连接页显示 64 pt，锁屏与车载状态使用更小的同一模板，底色和墨色交给 SwiftUI。
for scale in [2, 3] {
    let target = output.appendingPathComponent("LiveActivityAppIcon@\(scale)x.png")
    guard writePNG(menubar, width: 80 * scale, height: 48 * scale, keepsAlpha: true, to: target) else {
        fputs("无法生成 \(scale)x 回环字标\n", stderr)
        exit(1)
    }
}

// Windows 托盘没有系统模板着色：生成同轮廓的白/黑单色平方母版，由程序按任务栏深浅选择。
let traySize = 1024.0
let trayWidth = traySize * 7.0 / 8.0
let trayHeight = trayWidth * 15.0 / 25.0
let trayRect = CGRect(x: (traySize - trayWidth) / 2, y: (traySize - trayHeight) / 2, width: trayWidth, height: trayHeight)
guard let menubarInputData = try? Data(contentsOf: menubarInput),
      let menubarText = String(data: menubarInputData, encoding: .utf8) else {
    fputs("无法读取菜单栏回环模板\n", stderr)
    exit(1)
}
for (name, color) in [("white", "#ffffff"), ("black", "#000000")] {
    let tinted = menubarText.replacingOccurrences(of: "#000000", with: color)
    guard let data = tinted.data(using: .utf8),
          let image = NSImage(data: data),
          image.size == NSSize(width: 25, height: 15),
          writePNG(
              image, width: 1024, height: 1024, keepsAlpha: true, in: trayRect,
              to: output.appendingPathComponent("mimi-remote-tray-\(name)-master.png")
          ) else {
        fputs("无法生成 Windows 托盘 \(name) 单色母版\n", stderr)
        exit(1)
    }
}
