import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsView: View {
    let store: HostStore
    @State private var expandsPassed = false
    @State private var diagnosticsStore: DiagnosticsStore?
    @State private var expandsDoctorDetails = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let diagnosticsStore {
                        checksPane(diagnosticsStore)
                    } else {
                        ProgressView("正在加载诊断信息…")
                    }
                    DiagnosticLogsPane(store: store)
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
                .id("diagnostics.top")
            }
            .onChange(of: store.requestedDiagnosticsFocus) { _, focus in
                guard focus != nil else { return }
                proxy.scrollTo("diagnostics.top", anchor: .top)
                store.requestedDiagnosticsFocus = nil
                Task { await diagnosticsStore?.runPreflight() }
            }
        }
        .tint(Color.mimiControlAccent)
        .fileImporter(
            isPresented: Binding(
                get: { diagnosticsStore?.isPathPickerPresented ?? false },
                set: { diagnosticsStore?.isPathPickerPresented = $0 }
            ),
            allowedContentTypes: allowedPickerTypes,
            allowsMultipleSelection: false
        ) { result in
            Task { await diagnosticsStore?.completePathPicker(with: try? result.get().first) }
        } onCancellation: {
            Task { await diagnosticsStore?.completePathPicker(with: nil) }
        }
        .task {
            let controller = ensureDiagnosticsStore()
            store.requestedDiagnosticsFocus = nil
            await controller.runPreflight()
            await store.refreshDiagnostics()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard let diagnosticsStore, !diagnosticsStore.isPathPickerPresented, !diagnosticsStore.isApplyingFix else { return }
            Task { await diagnosticsStore.runPreflight() }
        }
        .onDisappear {
            diagnosticsStore?.cancel()
        }
    }

    private var allowedPickerTypes: [UTType] {
        switch diagnosticsStore?.pendingPathPicker {
        case .workspaceRoot, .none:
            [.folder]
        case .runtimeBinary:
            [.item]
        }
    }

    private var visibleActionError: String? {
        if let actionError = diagnosticsStore?.actionError {
            return actionError.message
        }
        if let lastError = store.lastError, !lastError.isEmpty {
            return "服务操作未完成，请重新检查当前状态。"
        }
        return nil
    }

    private func checksPane(_ controller: DiagnosticsStore) -> some View {
        let groups = DiagnosticCheckGroups(controller, lifecycle: store.lifecycle)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if controller.isChecking {
                    ProgressView().controlSize(.small).frame(width: 32)
                } else {
                    Image(systemName: groups.symbol)
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(groups.color)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(groups.title).font(.workspaceHeading).accessibilityAddTraits(.isHeader)
                    Text(groups.subtitle).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("重新检查", systemImage: "arrow.clockwise") {
                    Task {
                        await controller.refreshAll()
                        await store.refreshDiagnostics()
                    }
                }
                .disabled(controller.isChecking || controller.isApplyingFix)
            }
            if let recovery = controller.recoveryDiagnostic {
                HostRecoveryReadOnlyCard(diagnostic: recovery)
            }
            if let diagnostic = controller.preflightError, diagnostic != controller.recoveryDiagnostic {
                VStack(alignment: .leading, spacing: 10) {
                    Text(diagnostic.message).textSelection(.enabled)
                    if let fix = controller.availablePreflightAction, fix != .retry {
                        Button(OnboardingActionLabels.primaryTitle(
                            for: fix, code: diagnostic.code, isConfigured: controller.report?.configured == true
                        )) {
                            Task { await controller.performDiagnosticAction(diagnostic) }
                        }
                        .disabled(controller.isChecking || controller.isApplyingFix)
                    }
                }
                .workspaceGroup()
            }
            if let errorMessage = visibleActionError {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            if !controller.appliedFixes.isEmpty {
                Label("已修复 \(controller.appliedFixes.joined(separator: "、"))", systemImage: "checkmark.circle")
                    .foregroundStyle(Color.mimiSuccess)
            }
            if !groups.visible.isEmpty {
                checkRows(groups.visible, controller: controller).workspaceGroup()
            }
            if !groups.optional.isEmpty || !groups.passed.isEmpty || controller.canReadDoctor {
                VStack(alignment: .leading, spacing: 9) {
                    if !groups.optional.isEmpty {
                        DisclosureGroup("可选项目（\(groups.optional.count)）") {
                            checkRows(groups.optional, controller: controller).padding(.top, 10)
                        }
                        if !groups.passed.isEmpty || controller.canReadDoctor { Divider() }
                    }
                    if !groups.passed.isEmpty {
                        DisclosureGroup("已通过 \(groups.passed.count) 项检查", isExpanded: $expandsPassed) {
                            checkRows(groups.passed, controller: controller).padding(.top, 10)
                        }
                        if controller.canReadDoctor { Divider() }
                    }
                    if controller.canReadDoctor {
                        DisclosureGroup("底层诊断详情（只读）", isExpanded: $expandsDoctorDetails) {
                            VStack(alignment: .leading, spacing: 8) {
                                if controller.doctorChecks.isEmpty {
                                    Button("读取底层诊断详情") { Task { await controller.runReadOnlyDoctor() } }
                                        .disabled(controller.isChecking || controller.isApplyingFix)
                                }
                                ForEach(controller.doctorChecks) { check in
                                    DoctorDisplayCheckRow(check: check)
                                    if check.id != controller.doctorChecks.last?.id { Divider() }
                                }
                            }
                            .padding(.top, 8)
                        }
                    }
                }
                .workspaceGroup()
            }
        }
    }

    private func checkRows(_ checks: [OnboardingCheck], controller: DiagnosticsStore) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(checks) { check in
                PreflightDiagnosticRow(store: controller, check: check)
                if check.id != checks.last?.id { Divider().padding(.leading, 22) }
            }
        }
    }

    private func ensureDiagnosticsStore() -> DiagnosticsStore {
        if let diagnosticsStore { return diagnosticsStore }
        let created = DiagnosticsStore(
            dependencies: .live(hostStore: store, openDashboard: {
                store.workspace.navigate(.overview)
            }) { target in
                handleOpenSettings(target)
            },
            verifiedCapability: store.verifiedOnboardingCapability
        )
        diagnosticsStore = created
        return created
    }

    private func handleOpenSettings(_ target: OnboardingSettingsTarget) {
        switch target {
        case .loginItems:
            store.openLoginItemsSettings()
        case .filesAndFolders:
            store.openFilesAndFoldersSettings()
        case .localNetwork:
            store.openLocalNetworkSettings()
        case .photos:
            store.openPhotosPrivacySettings()
        case .fullDiskAccess:
            store.openFullDiskAccessSettings()
        case .dateTime:
            store.openDateTimeSettings()
        case .assistants:
            store.workspace.navigate(.assistants)
        case .managedConnection:
            store.workspace.reveal(.tailcat)
        case .connections:
            store.workspace.navigate(.connections)
        case .hostRecovery, .windowsFirewall, .windowsNetworkProfile:
            break
        }
    }

}

/// 需要处理的项目优先显示。可选项和已跳过项不计作通过。
struct DiagnosticCheckGroups {
    let visible: [OnboardingCheck]
    let optional: [OnboardingCheck]
    let passed: [OnboardingCheck]
    let title: String
    let subtitle: String
    let symbol: String
    let color: Color

    @MainActor
    init(_ controller: DiagnosticsStore, lifecycle: HostLifecycleState) {
        let recovery = controller.recoveryDiagnostic != nil
        let checks = controller.checks.filter { !(recovery && $0.id == .configStore) }
        let passed = checks.filter {
            $0.state == .ok && !$0.blocking && !controller.skippedCheckIDs.contains($0.id) &&
            controller.clickablePrimaryFix(for: $0) == nil && controller.clickableSecondaryFix(for: $0) == nil
        }
        let ids = Set(passed.map(\.id))
        let remaining = checks.filter { !ids.contains($0.id) }
        let urgent = remaining.filter { $0.blocking || $0.state == .error || $0.state == .actionNeeded }
        let urgentIDs = Set(urgent.map(\.id))
        self.passed = passed
        let other = remaining.filter { !urgentIDs.contains($0.id) }
        optional = other.filter { $0.state == .optional }
        visible = urgent + other.filter { $0.state != .optional }
        // 预检快照可能早于服务状态变化，不能用旧结果覆盖停止或启动失败。
        if !controller.isChecking, !recovery, controller.preflightError == nil,
           !checks.isEmpty, urgent.isEmpty, lifecycle != .ready {
            (title, symbol, color) = (lifecycle.title, lifecycle.symbolName, .secondary)
            subtitle = "上次环境检查通过 \(passed.count) 项"
            return
        }
        subtitle = lifecycle.title
        if controller.isChecking {
            (title, symbol, color) = ("正在检查…", "waveform.path.ecg", .secondary)
        } else if recovery {
            (title, symbol, color) = ("需要检查配置", "exclamationmark.triangle.fill", .orange)
        } else if controller.preflightError != nil || checks.isEmpty {
            (title, symbol, color) = ("检查未完成", "exclamationmark.circle", .orange)
        } else if !urgent.isEmpty {
            (title, symbol, color) = ("\(urgent.count) 项需要处理", "exclamationmark.triangle.fill", .orange)
        } else if remaining.isEmpty {
            (title, symbol, color) = ("环境检查全部通过", "checkmark.circle.fill", .mimiSuccess)
        } else {
            (title, symbol, color) = ("环境检查", "waveform.path.ecg", .mimiControlAccent)
        }
    }
}

private struct HostRecoveryReadOnlyCard: View {
    let diagnostic: OnboardingResolvedDiagnostic

    var body: some View {
        InfoCard("只读配置恢复信息") {
            Text(diagnostic.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let configPath = diagnostic.configPath {
                KeyValueRow(key: "保留的配置", value: configPath)
            }
            if let recoveryPath = diagnostic.recoveryPath {
                KeyValueRow(key: "恢复参考位置", value: recoveryPath)
            }

            Text("诊断界面不会自动覆盖配置，也不会轮换宿主配对身份（Token），原有配置文件已完整保留。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct PreflightDiagnosticRow: View {
    let store: DiagnosticsStore
    let check: OnboardingCheck
    @State private var expandsCandidates = false

    var body: some View {
        let resolved = store.diagnostic(for: check)
        let primaryFix = store.clickablePrimaryFix(for: check)
        let secondaryFix = store.clickableSecondaryFix(for: check)
        let isSkipped = store.skippedCheckIDs.contains(check.id)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 8) {
                OnboardingStateIcon(state: check.state)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(check.id.localizedTitle)
                            .font(.workspaceRow)
                        if let version = check.selectedOrDetectedVersion,
                           version.range(of: #"^v?[0-9]{1,6}(?:\.[0-9]{1,6}){1,2}(?:-(?:alpha|beta|rc)\.?[0-9]{0,4})?\z"#, options: .regularExpression) != nil {
                            Text(version.hasPrefix("v") ? version : "v\(version)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if check.blocking {
                            Text("需先处理")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.red)
                        } else if isSkipped {
                            Text("已跳过")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(rowMessage(resolved: resolved))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if primaryFix != nil || secondaryFix != nil {
                        HStack(spacing: 8) {
                            if let primaryFix {
                                Button(OnboardingActionLabels.primaryTitle(
                                    for: primaryFix,
                                    code: resolved?.code,
                                    isConfigured: store.report?.configured ?? false
                                )) {
                                    Task { await store.performCheckPrimaryAction(for: check) }
                                }
                                .controlSize(.small)
                                .disabled(store.isChecking || store.isApplyingFix)
                            }
                            if let secondaryFix {
                                Button(secondaryFix.label) {
                                    Task { await store.performCheckSecondaryAction(for: check) }
                                }
                                .controlSize(.small)
                                .disabled(store.isChecking || store.isApplyingFix)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }

            if let candidates = check.candidates, !candidates.isEmpty {
                DisclosureGroup("已检查的位置（\(candidates.count)）", isExpanded: $expandsCandidates) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { index, candidate in
                            HStack(spacing: 8) {
                                Text("候选位置 \(index + 1)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                Text(OnboardingActionLabels.candidateOutcome(candidate.outcome))
                                    .font(.caption2)
                                    .foregroundStyle(candidate.outcome == .selected ? Color.mimiSuccess : .secondary)
                            }
                        }
                    }
                    .padding(.top, 4)
                    .padding(.leading, 20)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func rowMessage(resolved: OnboardingResolvedDiagnostic?) -> String {
        if check.state == .checking {
            return "正在检查\(check.id.localizedTitle)…"
        }
        if check.state == .ok {
            return resolved?.message ?? "\(check.id.localizedTitle)已就绪。"
        }
        return resolved?.message ?? OnboardingCopyCatalog.safeFallbackCopy
    }
}

private struct DoctorDisplayCheckRow: View {
    let check: DoctorDisplayCheck
    @State private var expandsDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: check.ok ? "checkmark.circle.fill" : check.isWarning ? "exclamationmark.triangle.fill" : "xmark.circle.fill")
                    .foregroundStyle(check.ok ? Color.mimiPrimary : check.isWarning ? Color.orange : Color.red)
                VStack(alignment: .leading, spacing: 3) {
                    Text(check.localizedTitle)
                        .font(.callout.weight(.medium))
                    Text(check.sanitizedMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = check.sanitizedDetail, !check.ok {
                        DisclosureGroup("参考说明（只读）", isExpanded: $expandsDetail) {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(.top, 2)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct DiagnosticLogsPane: View {
    let store: HostStore
    @State private var confirmsClear = false
    @State private var exportDocument: DiagnosticLogDocument?
    @State private var presentsExporter = false
    @State private var exportError: String?
    @State private var expandsSanitizedLogs = false

    private func revealDebugLog() {
        let url = AgentdSupervisorCommand.debugLogURL(homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    var body: some View {
        let sanitizedLogs = DiagnosticLogSanitizer.eventLines(store.recentLogs)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("诊断日志").font(.workspaceHeading).accessibilityAddTraits(.isHeader)
                if store.isLoadingDiagnostics { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                Button("导出安全日志…", systemImage: "square.and.arrow.up") { Task { await prepareExport() } }
                    .disabled(isWorking)
                Menu("日志操作", systemImage: "ellipsis.circle") {
                    Button("刷新日志", systemImage: "arrow.clockwise") {
                        exportError = nil
                        Task { await store.refreshDiagnostics() }
                    }
                    .disabled(isWorking)
                    Button("在访达中显示调试日志", systemImage: "folder") { revealDebugLog() }
                    Divider()
                    Button("清除日志…", systemImage: "trash", role: .destructive) { confirmsClear = true }
                        .disabled(isWorking)
                }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton)
                .labelStyle(.iconOnly)
                .fixedSize()
                .help("刷新、查看或清除日志")
            }
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: detailedLoggingBinding) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("详细记录（15 分钟）").font(.workspaceRow)
                        Text(statusDescription).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .disabled(isWorking || store.diagnosticsStatus == nil)

                VStack(alignment: .leading, spacing: 4) {
                    Text("日志仅保存在本机，不会自动上传。安全日志在显示和导出前均已脱敏。")
                    Text("调试日志会额外记录方法名、会话 ID 和错误原因，不含消息内容，也不会随安全日志导出。")
                }
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let status = store.diagnosticsStatus {
                    Divider()
                    DiagnosticCapacityView(status: status)
                }
                if !sanitizedLogs.isEmpty {
                    Divider()
                    DisclosureGroup("最近的安全日志（\(sanitizedLogs.count) 条）", isExpanded: $expandsSanitizedLogs) {
                        Text(sanitizedLogs.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    }
                } else if store.diagnosticsStatus != nil && visibleError == nil && !store.isLoadingDiagnostics {
                    Text("暂无安全日志").foregroundStyle(.secondary)
                }
                if visibleError != nil {
                    Label("诊断日志操作未完成，请刷新后重试。", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.red)
                }
            }
            .workspaceGroup()
        }
        .confirmationDialog(
            "清除本机诊断日志？",
            isPresented: $confirmsClear,
            titleVisibility: .visible
        ) {
            Button("清除日志", role: .destructive) {
                Task { await store.clearDiagnostics() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前 Mac 上已保留的必要失败日志和临时详细日志都会删除，无法恢复。")
        }
        .fileExporter(
            isPresented: $presentsExporter,
            document: exportDocument,
            contentType: .plainText,
            defaultFilename: "mimi-remote-safe-diagnostics.jsonl"
        ) { result in
            if case .failure(let error) = result {
                exportError = error.localizedDescription
            }
            exportDocument = nil
        }
        .task(id: store.diagnosticsStatus?.expiresAt) {
            await refreshAfterExpiration()
        }
    }

    private var isWorking: Bool {
        store.isLoadingDiagnostics || store.isUpdatingDiagnostics || store.isExportingDiagnostics
    }

    private var detailedLoggingBinding: Binding<Bool> {
        Binding(
            get: { store.diagnosticsStatus?.enabled ?? false },
            set: { enabled in
                Task { await store.setDetailedDiagnostics(enabled) }
            }
        )
    }

    private var statusDescription: String {
        guard let status = store.diagnosticsStatus else {
            return store.isLoadingDiagnostics ? "正在读取记录状态…" : "无法获取记录状态，请确认本机服务正在运行。"
        }
        if status.enabled {
            if let expiration = status.expirationDate {
                return "将在 \(expiration.formatted(date: .abbreviated, time: .shortened)) 自动关闭，必要的失败日志仍会保留。"
            }
            return "详细记录已开启，到期时间暂不可用。"
        }
        return "默认只保留必要的失败日志。"
    }

    private var visibleError: String? {
        exportError ?? store.diagnosticsStatusError ?? store.diagnosticsLogError
    }

    private func prepareExport() async {
        exportError = nil
        guard let lines = await store.diagnosticExportLines() else { return }
        exportDocument = DiagnosticLogDocument(lines: DiagnosticLogSanitizer.eventLines(lines))
        presentsExporter = true
    }

    private func refreshAfterExpiration() async {
        guard store.diagnosticsStatus?.enabled == true,
              let expiration = store.diagnosticsStatus?.expirationDate else { return }
        let wait = max(0, expiration.timeIntervalSinceNow) + 0.5
        do {
            try await Task.sleep(for: .seconds(wait))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        await store.refreshDiagnostics()
    }
}

private struct DiagnosticCapacityView: View {
    let status: AgentDiagnosticsStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前文件 \(Self.bytes(status.currentBytes))，上一文件 \(Self.bytes(status.previousBytes))")
                    if status.debugBytes > 0 {
                        Text("本机调试日志 \(Self.bytes(status.debugBytes))")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.callout).foregroundStyle(.secondary)
                .padding(.vertical, 5)
            } label: {
                HStack {
                    Text("已用 \(Self.bytes(status.totalBytes)) / \(Self.bytes(status.maxTotalBytes))")
                    Spacer()
                    Text("保留 \(status.retentionDays) 天").foregroundStyle(.secondary)
                }
            }
            ProgressView(value: Double(min(status.totalBytes, status.maxTotalBytes)), total: Double(max(status.maxTotalBytes, 1)))
                .accessibilityLabel("日志空间")
            if status.droppedRecords > 0 {
                Label(
                    "有 \(status.droppedRecords) 条记录未保存，报告可能不完整。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private struct DiagnosticLogDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let contents: String

    init(lines: [String]) {
        contents = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    init(configuration: ReadConfiguration) throws {
        contents = configuration.file.regularFileContents.map {
            String(decoding: $0, as: UTF8.self)
        } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(contents.utf8))
    }
}
