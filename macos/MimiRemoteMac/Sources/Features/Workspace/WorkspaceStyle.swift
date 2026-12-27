import SwiftUI

extension Font {
    static let workspaceHeading = Font.system(size: 18, weight: .semibold)
    static let workspaceRow = Font.system(size: 14, weight: .medium)
}

extension HostStore {
    var workspaceNetworkSummary: String {
        let available = availablePairingNetworks
        let names = HostModuleGroup.connections.modules.compactMap { module -> String? in
            guard let network = module.network, available.contains(network) else { return nil }
            return module == .tailcat ? "内置连接" : module.title
        }
        return names.isEmpty ? "暂无可用连接方式" : names.joined(separator: "、") + "可用"
    }
}

struct WorkspaceModuleStatus: View {
    let store: HostStore
    let module: HostModuleID

    var body: some View {
        let status = store.moduleStateTitle(module)
        ModuleStateLabel(title: status, color: color(status), isWorking: status == "正在更新")
    }

    private func color(_ status: String) -> Color {
        if store.moduleError(module) != nil { return .red }
        if !store.moduleEnabled(module) { return .secondary }
        if status.contains("需要") || status.contains("暂不") { return .orange }
        if status == "可用" || status.contains("地址可用") { return .mimiSuccess }
        return .secondary
    }
}

extension View {
    func workspaceGroup(inset: CGFloat = 16) -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(inset)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
