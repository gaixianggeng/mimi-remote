import SwiftUI

struct CodexRuntimeUpdateNotice: View {
    let store: HostStore
    @State private var confirmation: CodexRuntimeVersions?

    private var update: CodexRuntimeUpdateStore { store.codexRuntimeUpdate }
    private var canInspect: Bool { store.owner == .macApp && store.codexEnabled }
    private var busy: Bool { store.isBusy || update.isChecking || update.isUpdating }

    var body: some View {
        if canInspect {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("共享后台").font(.headline)
                    Spacer()
                    if update.isChecking || update.isUpdating {
                        ProgressView().controlSize(.small)
                    }
                    Button("重新检查") { Task { await update.refresh() } }
                        .buttonStyle(.link)
                        .disabled(busy)
                }
                if let versions = update.versions {
                    versionRow("当前运行", versions.runningVersion)
                    if !versions.versionsMatch {
                        versionRow("已安装", versions.installedVersion)
                    }
                    if let action = versions.recoveryAction {
                        recovery(versions, action: action)
                    } else if !versions.versionsMatch {
                        Text("运行版本高于已安装版本，无需切换。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let error = update.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .textSelection(.enabled)
                        .font(.callout)
                } else if let notice = update.notice {
                    Label(notice, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Color.mimiSuccess)
                        .font(.callout)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .task { await update.refresh() }
            .alert(confirmationTitle, isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ), presenting: confirmation) { pending in
                Button("取消", role: .cancel) {}
                Button(pending.updateAvailable ? "断开并切换" : "断开并修复", role: .destructive) {
                    guard canInspect, !busy, pending == update.versions else { return }
                    Task {
                        await update.update(restart: true)
                        await store.refresh()
                    }
                }
            } message: { pending in
                Text("Mimi、终端和 Codex 桌面版的共享连接会短暂断开。正在执行的任务可能中断，已保存的会话不会删除。")
            }
        }
    }

    private var confirmationTitle: String {
        guard let pending = confirmation, pending.updateAvailable else { return "修复 Codex 共享连接？" }
        return "将 Codex 后台切换到 \(pending.installedVersion)？"
    }

    private func versionRow(_ title: String, _ version: String) -> some View {
        LabeledContent {
            Text(version).monospacedDigit().textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
        } label: {
            Text(title).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func recovery(_ versions: CodexRuntimeVersions, action: String) -> some View {
        if versions.featureMismatch == true {
            Text(versions.updateAvailable ? "切换时也会修复共享连接设置。" : "共享连接设置需要修复。")
                .font(.callout)
        }
        if let connections = versions.connections, connections.total > 0 {
            Label("有 \(connections.total) 个共享连接，操作时会短暂断开。", systemImage: "person.2")
                .font(.callout)
                .help("Mimi \(connections.mimi) 个，Codex \(connections.codex) 个，其他 \(connections.other) 个")
        } else if versions.connections == nil {
            Text("暂时无法确认共享连接数，请先确认没有任务在运行。")
                .font(.callout)
        }
        Button {
            confirmation = versions
        } label: {
            Text(update.isUpdating ? (versions.updateAvailable ? "正在切换…" : "正在修复…") : "\(action)…")
                .frame(maxWidth: .infinity)
        }
        .disabled(busy)
        .controlSize(.regular)
    }
}
