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
                Text(group.title).font(.workspaceHeading).accessibilityAddTraits(.isHeader)
                VStack(spacing: 3) {
                    ForEach(group.modules) { module in
                        let selected = selection.selected == module && selection.isPresented
                        Button {
                            selection.reveal(module)
                        } label: {
                            moduleRow(module)
                        }
                        .buttonStyle(WorkspaceRowStyle(selected: selected))
                        .focused($focus, equals: module)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityHint("查看\(module.title)的详情和设置")
                        .accessibilityIdentifier("module.\(module.id)")
                        if module != group.modules.last { Divider().padding(.leading, 54) }
                    }
                }
                .workspaceGroup(inset: 5)
                if store.owner == .homebrew {
                    Text("接管为 App 服务后可以管理这些设置。").foregroundStyle(.secondary)
                } else if group == .connections && store.availablePairingNetworks.isEmpty {
                    Text("暂时没有可用的连接方式，请选择一种方式查看设置。").foregroundStyle(.secondary)
                } else if group == .agents && !group.modules.contains(where: store.moduleEnabled) {
                    Text("至少启用一个代理，才能配对移动设备。").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 800, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tint(Color.mimiControlAccent)
    }

    private func moduleRow(_ module: HostModuleID) -> some View {
        let windows = AgentUsage.windows(for: module, store: store)
        let info = HStack(spacing: 12) {
            if let mark = module.brandMark {
                RuntimeBrandMarkIcon(mark: mark, size: 28, isMuted: !store.moduleEnabled(module))
                    .frame(width: 32)
            } else {
                Image(systemName: module.symbol)
                    .font(.title2).frame(width: 32).foregroundStyle(Color.mimiControlAccent)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(module.title).font(.workspaceRow)
                if let subtitle = subtitle(for: module) {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        let status = HStack(spacing: 12) {
            WorkspaceModuleStatus(store: store, module: module)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) {
                info.frame(minWidth: 192, alignment: .leading)
                Spacer(minLength: 0)
                if !windows.isEmpty {
                    AgentUsage(module: module, windows: windows)
                }
                status.frame(minWidth: module.isAgent ? 88 : 0, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack { info; Spacer(minLength: 0); status }
                if !windows.isEmpty {
                    AgentUsage(module: module, windows: windows)
                        .padding(.leading, 44)
                }
            }
            .padding(.vertical, 10)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: module.isAgent ? 74 : 58)
        .contentShape(Rectangle())
    }

    private func subtitle(for module: HostModuleID) -> String? {
        if module.isAgent && store.moduleEnabled(module) {
            return MenuRuntimePresentation.versionText(for: store.runtime(for: module))
        }
        return ModuleRowPresentation.subtitle(for: module)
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
                    Text(selection.selected.title).font(.workspaceHeading)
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
        .tint(Color.mimiControlAccent)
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

/// 仅展示详情已有的有效额度快照。未上报额度的代理不填占位读数。
private struct AgentUsage: View {
    let module: HostModuleID
    let windows: [Entry]

    struct Entry {
        let label: String
        let value: Double
        let percentage: String
    }

    static func windows(for module: HostModuleID, store: HostStore) -> [Entry] {
        guard module.isAgent, store.lifecycle == .ready, store.status?.runtimeStatus?.isExpired() == false,
              store.moduleEnabled(module), store.moduleError(module) == nil,
              let runtime = store.runtime(for: module), runtime.enabled,
              runtime.state == .available || runtime.state == .connected,
              let windows = runtime.rateLimits?.windows else { return [] }
        return windows.compactMap { window in
            guard let fraction = window.remainingFraction, let remaining = window.remainingPercentText else {
                return nil
            }
            return Entry(label: window.durationLabel, value: fraction, percentage: remaining)
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                Text("剩余").font(.callout).foregroundStyle(.secondary)
                readings
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("剩余额度").font(.callout).foregroundStyle(.secondary)
                readings
            }
        }
    }

    @ViewBuilder private var readings: some View {
        ForEach(Array(windows.enumerated()), id: \.offset) { _, item in
            VStack(spacing: 4) {
                HStack {
                    Text(item.label).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(item.percentage).fontWeight(.medium)
                }
                .font(.callout.monospacedDigit())
                ProgressView(value: item.value)
                    .tint(module == .claude ? Color.orange : .mimiControlAccent)
                    .controlSize(.small)
            }
            .frame(minWidth: 84)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(module.title)，\(item.label) 剩余 \(item.percentage)")
        }
    }
}
