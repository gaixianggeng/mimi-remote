import SwiftUI

/// 按在线快照展示最多两个终端，完整名单和状态由旁边的可访问列表提供。
struct ConnectionOrbit: View {
    let platforms: [String]
    let localImage: NSImage?
    @AppStorage(WorkspaceCover.preference) private var cover = WorkspaceCover.defaultCover
    private var picture: DeviceWallpaper {
        DeviceWallpaper(cover: cover, localImage: localImage)
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { canvas in
            let scale = min(canvas.size.width / 460, canvas.size.height / 320)
            ZStack {
                ripples.accessibilityHidden(true)
                MacBookFace(picture: picture)
                ForEach(platforms.prefix(2).indices, id: \.self) { index in
                    satellite(platforms[index])
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        .position(x: index == 0 ? 56 : 404, y: index == 0 ? 103 : 217)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: platforms)
            .frame(width: 460, height: 320)
            .scaleEffect(scale)
            .position(x: canvas.size.width / 2, y: canvas.size.height / 2)
        }
        .accessibilityHidden(true)
    }

    private var ripples: some View {
        let tint = scheme == .dark ? Color(red: 0.60, green: 0.68, blue: 1)
                                   : Color(red: 0.35, green: 0.39, blue: 0.77)
        return ZStack {
            RadialGradient(colors: [tint.opacity(0.18), tint.opacity(0.06), .clear],
                           center: .center, startRadius: 42, endRadius: 215)
            ForEach(0..<4) { ring in
                let diameter = 226 + 74 * CGFloat(ring)
                Circle()
                    .stroke(tint.opacity(0.25 - 0.045 * Double(ring)), lineWidth: 0.85)
                    .frame(width: diameter, height: diameter)
            }
            if !platforms.isEmpty {
                ForEach(0..<2) { index in
                    Circle()
                        .fill(tint.opacity(0.62))
                        .frame(width: 5, height: 5)
                        .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1))
                        .shadow(color: tint, radius: 5)
                        .offset(x: index == 0 ? -106 : 106, y: index == 0 ? -106 : 106)
                }
            }
        }
        .frame(width: 460, height: 320)
        .mask {
            Circle().fill(RadialGradient(colors: [.white, .clear], center: .center,
                                         startRadius: 100, endRadius: 160))
                .frame(width: 320, height: 320)
                .scaleEffect(x: 1.45, y: 1)
        }
    }

    @ViewBuilder private func satellite(_ platform: String) -> some View {
        switch platform {
        case "ipad", "iphone":
            HandheldFace(picture: picture, phone: platform == "iphone")
        case "mac":
            MacBookFace(picture: picture).scaleEffect(0.38)
        default:
            Circle().fill(.thinMaterial).frame(width: 30, height: 30)
                .overlay(Circle().fill(.indigo.opacity(0.45)).frame(width: 10, height: 10))
        }
    }
}

private let aluminium = LinearGradient(
    colors: [.init(white: 0.48), .init(white: 0.96), .init(white: 0.66),
             .init(white: 0.88), .init(white: 0.55)],
    startPoint: .topLeading, endPoint: .bottomTrailing
)

private struct DeviceWallpaper: View {
    let cover: WorkspaceCover
    let localImage: NSImage?

    var body: some View {
        if let localImage {
            Image(nsImage: localImage).resizable().scaledToFill()
        } else {
            GeometryReader { proxy in
                let size = proxy.size
                // 竖屏设备对准机身。地球之弧原片下沿有一行档案编号，取景时避开。
                let scale: CGFloat = cover == .horizon ? 1.08 : 1
                let width = max(size.width, size.height * cover.framing.aspect) * scale
                let height = width / cover.framing.aspect
                let offset = min(width * (focusX - 0.5), (width - size.width) / 2)
                Image(cover.rawValue).resizable()
                    .frame(width: width, height: height)
                    .position(x: size.width / 2 - offset, y: size.height / 2)
            }
        }
    }

    private var focusX: CGFloat {
        switch cover {
        case .rollout: 0.66
        case .moonlit: 0.58
        default: 0.5
        }
    }
}

private struct DeviceDisplay: View {
    let picture: DeviceWallpaper
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat

    var body: some View {
        picture
            .frame(width: width, height: height)
            .overlay(LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.07)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

private struct MacBookFace: View {
    let picture: DeviceWallpaper
    var body: some View {
        VStack(spacing: 0) {
            let shell = UnevenRoundedRectangle(topLeadingRadius: 9, bottomLeadingRadius: 1,
                                               bottomTrailingRadius: 1, topTrailingRadius: 9)
            shell.fill(Color(white: 0.075))
                .frame(width: 206, height: 135)
                .overlay(shell.strokeBorder(aluminium, lineWidth: 1.35))
                .overlay(alignment: .top) {
                    DeviceDisplay(picture: picture, width: 198, height: 126, radius: 5.5)
                        .overlay(alignment: .top) {
                            UnevenRoundedRectangle(bottomLeadingRadius: 2, bottomTrailingRadius: 2)
                                .fill(Color(white: 0.075))
                                .frame(width: 24, height: 4.5)
                                .overlay(camera)
                        }
                        .padding(.top, 4)
                }
            base
        }
        .background(alignment: .bottom) {
            Ellipse().fill(.black.opacity(0.30))
                .frame(width: 222, height: 6)
                .blur(radius: 5)
                .offset(y: 4)
        }
        .shadow(color: .black.opacity(0.14), radius: 14, y: 9)
    }

    private var base: some View {
        let lip = UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6)
        return lip.fill(LinearGradient(colors: [.white, Color(white: 0.79), Color(white: 0.50)],
                                       startPoint: .top, endPoint: .bottom))
            .frame(width: 244, height: 6)
            .overlay(lip.fill(LinearGradient(colors: [.black.opacity(0.44), .clear, .clear,
                                                      .clear, .black.opacity(0.36)],
                                             startPoint: .leading, endPoint: .trailing)))
            .overlay(alignment: .top) {
                UnevenRoundedRectangle(bottomLeadingRadius: 3, bottomTrailingRadius: 3)
                    .fill(Color.black.opacity(0.22))
                    .frame(width: 38, height: 2.5)
            }
    }
}

private var camera: some View {
    Circle().fill(Color(red: 0.14, green: 0.17, blue: 0.24))
        .frame(width: 1.5, height: 1.5)
}

private struct HandheldFace: View {
    let picture: DeviceWallpaper
    let phone: Bool

    var body: some View {
        let width: CGFloat = phone ? 46 : 78
        let height: CGFloat = phone ? 95 : 106
        let radius: CGFloat = phone ? 8.5 : 6
        let inset: CGFloat = phone ? 2.4 : 5
        let shell = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shell.fill(Color(white: 0.075))
            .frame(width: width, height: height)
            .overlay(shell.strokeBorder(aluminium, lineWidth: 1.15))
            .overlay {
                DeviceDisplay(picture: picture, width: width - inset * 2, height: height - inset * 2,
                             radius: phone ? 6.5 : 2)
            }
            .overlay(alignment: .top) {
                if phone {
                    Capsule().fill(.black).frame(width: 13, height: 3.5)
                        .overlay(camera.offset(x: 3.8))
                        .padding(.top, 3.5)
                } else {
                    camera.padding(.top, 2)
                }
            }
            .overlay(alignment: .bottom) {
                Capsule().fill(.white.opacity(0.88))
                    .frame(width: phone ? 15 : 20, height: 0.9)
                    .padding(.bottom, inset + 1.6)
            }
            .shadow(color: .black.opacity(0.20), radius: 3, y: 2)
            .shadow(color: .black.opacity(0.16), radius: 11, y: 8)
    }
}
