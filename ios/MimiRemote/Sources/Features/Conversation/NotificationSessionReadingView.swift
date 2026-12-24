import SwiftUI

/// 授权前只显示空的会话页。正文使用纯文本，不解析链接、远程图片、表单或工具动作。
struct NotificationSessionReadingView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let reading: NotificationReading?
    let reference: String?
    let close: () -> Void
    let retry: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: close) {
                    Image(systemName: "xmark").font(.body.weight(.medium))
                        .frame(width: 44, height: 44).contentShape(Circle())
                }
                .accessibilityLabel(L10n.text("ui.close"))
                .keyboardShortcut(.cancelAction)
                Text(L10n.text("ui.session"))
                    .font(themeStore.uiFont(.headline, weight: .semibold))
                Spacer()
                if reading?.reply != nil {
                    Label(L10n.text("ui.read_only"), systemImage: "lock")
                        .font(themeStore.uiFont(.subheadline))
                        .foregroundStyle(tokens.secondaryText)
                }
            }
            .padding(.leading, 8).padding(.trailing, 20).padding(.vertical, 6)
            Divider()
            if let reading, let text = reading.reply?.text {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Label(reading.isTarget ? L10n.text("ui.notification_reply") : L10n.text("ui.notification_saved_reply"),
                              systemImage: reading.isTarget ? "text.bubble" : "clock")
                            .font(themeStore.uiFont(.subheadline, weight: .semibold))
                            .foregroundStyle(tokens.secondaryText)
                        Text(verbatim: text)
                            .font(themeStore.uiFont(.body))
                            .lineSpacing(5)
                            .fixedSize(horizontal: false, vertical: true)
                            .privacySensitive()
                            .onAppear {
                                NotificationRouteDiagnostics.record(
                                    stage: NotificationRouteDiagnostics.Stage.reading,
                                    outcome: reading.isTarget ? "target_visible" : "previous_visible",
                                    reason: reading.fromCache ? "local" : "host", correlation: reference,
                                    elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: reading.authorizedAt)
                                )
                            }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, 22).padding(.vertical, 28)
                    .frame(maxWidth: .infinity)
                }
                Divider()
                HStack(spacing: 10) {
                    switch reading.phase {
                    case .syncing:
                        ProgressView().controlSize(.small)
                        Text(reading.isTarget ? L10n.text("ui.notification_sync_history") : L10n.text("ui.notification_sync_reply"))
                    case .retry:
                        Text(L10n.text("ui.notification_sync_failed"))
                        Button(action: retry) {
                            Label(L10n.text("ui.retry"), systemImage: "arrow.clockwise")
                                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .foregroundStyle(tokens.accentText)
                    case .historyAvailable:
                        Button(action: close) {
                            Text(L10n.text("ui.open_in_session")).frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .foregroundStyle(tokens.accentText)
                    }
                }
                .font(themeStore.uiFont(.subheadline))
                .foregroundStyle(tokens.secondaryText)
                .frame(minHeight: 44).padding(.horizontal, 16).padding(.vertical, 6)
            } else {
                LoadingStateView(message: L10n.text("ui.loading_session_records"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(tokens.primaryText)
        .background(tokens.background.ignoresSafeArea())
        .accessibilityAction(.escape, close)
        .onAppear {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.reading, outcome: "detail_visible", correlation: reference
            )
        }
    }
}
