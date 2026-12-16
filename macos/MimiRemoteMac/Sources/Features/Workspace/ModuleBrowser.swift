import SwiftUI

struct ModuleBrowser: View {
    let store: HostStore
    let group: HostModuleGroup
    @Binding var selection: ModuleSelection
    @ScaledMetric private var splitWidth: CGFloat = 675
    @FocusState private var focus: HostModuleID?

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width < splitWidth {
                if selection.isPresented {
                    detail(compact: true)
                } else {
                    moduleList
                }
            } else {
                moduleList
                    .inspector(isPresented: $selection.isPresented) {
                        detail(compact: false)
                            .inspectorColumnWidth(min: 288, ideal: 324, max: 390)
                    }
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    selection.isPresented.toggle()
                } label: {
                    Label(selection.isPresented ? "收起详情" : "显示详情", systemImage: "sidebar.right")
                }
                .keyboardShortcut("i", modifiers: [.option, .command])
                .help(selection.isPresented ? "收起详情 (Esc)" : "显示详情 (⌥⌘I)")
            }
        }
        .onExitCommand {
            if store.workspace.sheet == nil { selection.isPresented = false }
        }
        .onChange(of: selection.isPresented) { _, open in
            if !open { focus = selection.selected }
        }
    }

    private var moduleList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if group == .connections {
                    ClientPanel(store: store)
                        .padding(.bottom, 6)
                }
                Text(group.title).font(.title3.weight(.semibold))
                VStack(spacing: 3) {
                    ForEach(group.modules) { module in
                        let selected = selection.selected == module && selection.isPresented
                        let status = store.moduleStateTitle(module)
                        Button {
                            selection.reveal(module)
                        } label: {
                            HStack(spacing: 12) {
                                ModuleRowIcon(module: module)
                                    .font(.title2).frame(width: 30)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(module.title).fontWeight(.medium)
                                    if let subtitle = ModuleRowPresentation.subtitle(for: module) {
                                        Text(subtitle).font(.callout).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                ModuleStateLabel(title: status, color: color(of: module, status: status),
                                                 isWorking: status == "正在更新")
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 58)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(WorkspaceRowStyle(selected: selected))
                        .focused($focus, equals: module)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityHint("查看\(module.title)的详情和设置")
                        .accessibilityIdentifier("module.\(module.id)")
                        if module != group.modules.last { Divider().padding(.leading, 54) }
                    }
                }
                if store.owner == .homebrew {
                    Text("接管为 App 服务后可以管理这些设置。").foregroundStyle(.secondary)
                } else if group == .connections && store.availablePairingNetworks.isEmpty {
                    Text("暂时没有可用的连接方式，请选择一种方式查看设置。").foregroundStyle(.secondary)
                } else if group == .agents && !group.modules.contains(where: store.moduleEnabled) {
                    Text("至少启用一个代理，才能配对移动设备。").foregroundStyle(.secondary)
                }
            }
            .padding(22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func color(of module: HostModuleID, status: String) -> Color {
        if store.moduleError(module) != nil { return .red }
        if !store.moduleEnabled(module) { return .secondary }
        if status.contains("需要") || status.contains("暂不") { return .orange }
        if status == "可用" || status.contains("地址可用") { return .mimiSuccess }
        return .secondary
    }

    private func detail(compact: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if compact {
                    Button("返回\(group == .agents ? "代理" : "连接")", systemImage: "chevron.left") {
                        selection.isPresented = false
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
                HStack(spacing: 10) {
                    ModuleRowIcon(module: selection.selected).font(.title2)
                    Text(selection.selected.title).font(.title3.weight(.semibold))
                    Spacer()
                    if !compact {
                        Button("收起详情", systemImage: "xmark.circle.fill") { selection.isPresented = false }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                            .foregroundStyle(.secondary).font(.title3)
                            .keyboardShortcut(.cancelAction)
                            .help("收起详情 (Esc)")
                    }
                }
                Divider()
                ModuleSwitch(store: store, module: selection.selected)
                Divider()
                if selection.selected == .codex {
                    if store.owner == .macApp && store.codexEnabled {
                        CodexRuntimeUpdateNotice(store: store)
                        Divider()
                    }
                    Button("连接 Codex 桌面版…") { store.workspace.sheet = .codexSetup }
                        .disabled(store.workspace.isDemo)
                }
                ModuleDetailView(store: store, module: selection.selected)
            }
            .padding(18)
        }
        .id(selection.selected)
        .accessibilityIdentifier("module.detail")
    }
}

private struct ModuleSwitch: View {
    let store: HostStore
    let module: HostModuleID
    @State private var request: Bool?
    @State private var canUndo = false

    private var lastNetwork: Bool {
        !module.isAgent && store.moduleEnabled(module) &&
        HostModuleGroup.connections.modules.filter(store.moduleEnabled).count == 1
    }

    var body: some View {
        let enabled = store.moduleEnabled(module)
        Toggle("启用\(module.title)", isOn: Binding(
            get: { enabled },
            set: { if $0 != enabled { request = $0 } }
        ))
        .toggleStyle(.switch)
        .tint(Color.mimiControlAccent)
        .disabled(!store.canChangeModule(module) || store.isUpdatingDeepSeek)
        .accessibilityValue(store.moduleStateTitle(module))
        .alert(lastNetwork ? "关闭最后一种连接方式？" : "\(enabled ? "关闭" : "启用")\(module.title)？",
               isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
               presenting: request) { target in
            Button("取消", role: .cancel) {}
            Button(target ? "启用" : "关闭", role: target ? nil : .destructive) {
                guard store.canChangeModule(module), store.moduleEnabled(module) != target else { return }
                Task {
                    await store.setModule(module, enabled: target)
                    canUndo = !target && !store.moduleEnabled(module) && store.moduleError(module) == nil
                }
            }
        } message: { target in
            Text(ModuleChangePresentation.impact(module, enabled: target))
        }
        if module != .tailcat || enabled {
            Label(module == .tailcat ? "关闭会断开使用内置连接的设备。" : "更改可能会短暂中断移动设备的连接。",
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        if canUndo, !enabled {
            Button("撤销关闭…") { request = true }.disabled(!store.canChangeModule(module))
        }
    }
}
