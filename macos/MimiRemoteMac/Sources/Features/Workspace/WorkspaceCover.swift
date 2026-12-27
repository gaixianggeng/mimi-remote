import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum WorkspaceCover: String, CaseIterable, Identifiable {
    case rollout = "OrbitRollout"
    case moonlit = "OrbitMoonlit"
    case horizon = "OrbitHorizon"
    case atlantis = "OrbitAtlantis"
    case bahamas = "OrbitBahamas"
    case discovery = "OrbitDiscovery"
    case harmony = "OrbitHarmony"
    case nightFlight = "OrbitNightFlight"

    static let defaultCover: Self = .moonlit
    static let preference = "workspace.appearance.cover"
    var id: Self { self }

    var title: String {
        switch self {
        case .rollout: "亚特兰蒂斯号 · 整装待发"
        case .moonlit: "亚特兰蒂斯号 · 月下转运"
        case .horizon: "奋进号 · 地球之弧"
        case .atlantis: "亚特兰蒂斯号 · 云海"
        case .bahamas: "亚特兰蒂斯号 · 巴哈马"
        case .discovery: "发现号 · 交会"
        case .harmony: "发现号 · 运送和谐舱"
        case .nightFlight: "亚特兰蒂斯号 · 俯瞰"
        }
    }

    var credit: String {
        switch self {
        case .rollout: "STS-117  ·  NASA / Kim Shiflett"
        case .moonlit: "STS-86  ·  NASA / KSC"
        case .horizon: "STS-130  ·  NASA / JSC"
        case .atlantis: "STS-129  ·  NASA / Nicole Stott"
        case .bahamas: "STS-135  ·  NASA / Ron Garan"
        case .discovery: "STS-131  ·  NASA"
        case .harmony: "STS-120  ·  NASA"
        case .nightFlight: "STS-135  ·  NASA"
        }
    }

    // 坐标按原片归一化。在宽窗口保留完整机翼，在窄窗口为左侧标题留出空间。
    var framing: (aspect: CGFloat, x: CGFloat, y: CGFloat, scale: CGFloat, fade: CGFloat, backdrop: Color) {
        switch self {
        case .rollout:
            (3000/2008, 0.60, 0.402, 1.86, 0.23, Color(red: 0.21, green: 0.28, blue: 0.37))
        case .moonlit:
            (2280/1521, 0.54, 0.397, 1.985, 0.23, Color(red: 0.08, green: 0.13, blue: 0.22))
        case .horizon:
            (6048/4147, 0.513, 0.487, 2.81, 0.23, Color(red: 0.07, green: 0.09, blue: 0.14))
        case .atlantis:
            (3072/2098, 0.546, 0.556, 3.19, 0.19, Color(red: 0.065, green: 0.12, blue: 0.18))
        case .bahamas:
            (4288/2848, 0.568, 0.493, 3.54, 0.18, Color(red: 0.10, green: 0.18, blue: 0.26))
        case .discovery:
            (4256/2913, 0.621, 0.475, 2.00, 0.32, Color(red: 0.02, green: 0.18, blue: 0.26))
        case .harmony:
            (3072/2040, 0.481, 0.510, 1.734, 0.12, Color(red: 0.12, green: 0.25, blue: 0.41))
        case .nightFlight:
            (4288/2848, 0.475, 0.50, 1.50, 0.059, .black)
        }
    }

    nonisolated static func readLocalImage(_ url: URL) -> CGImage? {
        guard url.isFileURL else { return nil }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3200
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

struct CoverArtwork: View {
    let cover: WorkspaceCover
    var localImage: NSImage?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let moonlit = cover == .moonlit && localImage == nil
            ZStack {
                if let localImage {
                    Image(nsImage: localImage).resizable().scaledToFill()
                        .frame(width: size.width, height: size.height)
                } else {
                    photo(in: size)
                }
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.83), location: 0),
                    .init(color: .black.opacity(contrast == .increased || localImage != nil ? 0.80 : 0.66), location: moonlit ? 0.32 : 0.37),
                    .init(color: .black.opacity(contrast == .increased || localImage != nil ? 0.64 : 0.25),
                          location: moonlit ? 0.425 : 0.55),
                    .init(color: .clear, location: moonlit ? 0.5 : 0.66)
                ], startPoint: .leading, endPoint: .trailing)
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.78),
                    .init(color: .black.opacity(0.46), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .frame(width: size.width, height: size.height).clipped()
        }.accessibilityHidden(true)
    }

    private func photo(in size: CGSize) -> some View {
        let frame = cover.framing
        let width = min(size.height * frame.scale, size.width * 1.56)
        let height = width / frame.aspect
        let left = max(size.width - width, size.width * 0.69 - width * frame.x)
        return frame.backdrop.overlay(alignment: .topLeading) {
            Image(cover.rawValue).resizable().interpolation(.high)
                .frame(width: width, height: height)
                .mask(LinearGradient(stops: [
                    .init(color: .clear, location: 0), .init(color: .white, location: frame.fade)
                ], startPoint: .leading, endPoint: .trailing))
                .offset(x: left, y: size.height * 0.5 - height * frame.y)
        }
    }
}

struct CoverPickerButton: View {
    let workspace: WorkspaceState
    var inSettings = false
    @AppStorage(WorkspaceCover.preference) private var cover = WorkspaceCover.defaultCover
    @State private var choosing = false
    @State private var importing = false
    @State private var failed = false
    @Environment(\.accessibilityReduceTransparency) private var opaque

    private var title: String { workspace.localCover == nil ? cover.title : "本地照片" }

    var body: some View {
        Group {
            if inSettings {
                HStack(spacing: 10) {
                    CoverArtwork(cover: cover, localImage: workspace.localCover)
                        .frame(width: 70, height: 31)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Button(title) { choosing = true }
                        .help("更换概览封面")
                }
            } else {
                Button { choosing = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "photo.on.rectangle")
                        Text(workspace.localCover == nil ? cover.credit : "更换封面")
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.black.opacity(opaque ? 1 : 0.52), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .help("更换封面")
        .accessibilityLabel("更换封面，当前为\(title)")
        .accessibilityIdentifier("workspace.cover")
        .popover(isPresented: $choosing) { choices }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.jpeg, .png, .heic, .webP, .tiff]) { result in
            guard let url = try? result.get() else { failed = true; return }
            let request = workspace.beginCoverImport()
            Task { @MainActor in
                let image = await Task.detached(priority: .userInitiated) { WorkspaceCover.readLocalImage(url) }.value
                let photo = image.map { NSImage(cgImage: $0, size: .zero) }
                if workspace.finishCoverImport(request, image: photo), photo == nil { failed = true }
            }
        }
        .alert("无法打开这张照片", isPresented: $failed) {
            Button("好", role: .cancel) {}
        } message: { Text("请重新选择一张可读取的图片。") }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("更换封面").font(.headline)
                Spacer()
                Button("选取本地照片…") {
                    choosing = false
                    DispatchQueue.main.async { importing = true }
                }
            }
            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 12) {
                ForEach(WorkspaceCover.allCases) { item in
                    Button {
                        cover = item
                        workspace.useBuiltInCover()
                        choosing = false
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            CoverArtwork(cover: item).frame(height: 57)
                                .clipShape(.rect(cornerRadius: 8))
                                .overlay(alignment: .topLeading) {
                                    if cover == item && workspace.localCover == nil {
                                        Image(systemName: "checkmark.circle.fill")
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.black, .white)
                                            .padding(6)
                                    }
                                }
                            Text(item.title).font(.caption)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(item.credit)
                    .accessibilityAddTraits(cover == item && workspace.localCover == nil ? .isSelected : [])
                }
            }
            Text("内置封面会自动记住。本地照片只在本次运行期间显示。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(width: 362)
    }
}
