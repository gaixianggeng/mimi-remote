import SwiftUI

/// 会话列表展示磁盘缓存索引时的轻量顶部状态文案模型。
struct SessionIndexCacheBannerModel: Equatable {
    let isSyncing: Bool
    let text: String

    static func resolve(
        isShowingCachedSessionIndex: Bool,
        capturedAt: Date?,
        isSyncing: Bool,
        isNetworkUnavailable: Bool,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> Self? {
        guard isShowingCachedSessionIndex else {
            return nil
        }
        if isSyncing && !isNetworkUnavailable {
            return Self(
                isSyncing: true,
                text: L10n.text("ui.session_cache_syncing")
            )
        }
        if let capturedAt {
            let formatted = SessionListPresentation.timestampText(
                for: capturedAt,
                now: now,
                calendar: calendar,
                locale: locale
            )
            if !formatted.isEmpty {
                return Self(
                    isSyncing: false,
                    text: L10n.format("ui.session_cache_last_synced_at", formatted)
                )
            }
        }
        return Self(
            isSyncing: false,
            text: L10n.text("ui.session_cache_showing")
        )
    }

    @MainActor
    static func resolve(
        appStore: AppStore,
        sessionStore: SessionStore,
        visiblePreviews: [AgentSession]? = nil,
        now: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> Self? {
        if visiblePreviews?.isEmpty == true { return nil }
        let refreshingVisible = visiblePreviews?.contains { row in
            sessionStore.sessionLibraryPendingRuntimes.contains(
                SessionStore.normalizedRuntimeProvider(row.runtimeProvider ?? row.source)
            )
        } ?? sessionStore.isRefreshingSessionLibraryIndex
        let oldestVisible = visiblePreviews?.compactMap { sessionStore.sessionIndexConfirmedAtByID[$0.id] }.min()
        let isSyncing = sessionStore.isEstablishingConnection
            || sessionStore.isLoading
            || refreshingVisible
            || appStore.connectionStatus == .testing
        return resolve(
            isShowingCachedSessionIndex: sessionStore.isShowingCachedSessionIndex,
            capturedAt: oldestVisible ?? sessionStore.cachedSessionIndexCapturedAt,
            isSyncing: isSyncing,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            now: now ?? sessionStore.sessionListNow(),
            calendar: calendar,
            locale: locale
        )
    }
}

/// 挂在 `SessionListView` `.content` 顶部的轻量缓存同步指示条。
/// 独立拆出以最小化对 `SessionListView.swift` 的侵入，并避免膨胀其值类型体积。
struct SessionIndexCacheStatusBannerRow: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore

    let tokens: ThemeTokens
    let isEmbeddedCompactScroll: Bool
    let visiblePreviews: [AgentSession]

    var body: some View {
        if let model = SessionIndexCacheBannerModel.resolve(
            appStore: appStore,
            sessionStore: sessionStore,
            visiblePreviews: visiblePreviews
        ) {
            let banner = SessionIndexCacheStatusStrip(model: model, tokens: tokens)
                .frame(maxWidth: WorkspaceStripLayout.maxContentWidth - 40, alignment: .leading)
                .frame(maxWidth: .infinity)
            if isEmbeddedCompactScroll {
                banner
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            } else {
                banner
                    .listRowInsets(.init(top: 6, leading: 20, bottom: 6, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
    }
}

private struct SessionIndexCacheStatusStrip: View {
    @EnvironmentObject private var themeStore: ThemeStore

    let model: SessionIndexCacheBannerModel
    let tokens: ThemeTokens

    var body: some View {
        HStack(spacing: 8) {
            if model.isSyncing {
                ProgressView()
                    .controlSize(.mini)
                    .tint(tokens.secondaryText)
            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.secondaryText)
                    .accessibilityHidden(true)
            }
            Text(model.text)
                .font(themeStore.uiFont(.caption, weight: .medium))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            tokens.surface,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tokens.border.opacity(0.65), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sessions.cacheStatusBanner")
    }
}
