import SwiftUI

struct DotAvailability: Decodable, Equatable {
    let enabled: Bool
    let conversationId: String?
    var latestReplyId: String?
}

/// Generic Dots character from https://learn.chatgpt.com/docs/dots, tinted with the host theme.
struct DotMark: View {
    let size: CGFloat

    var body: some View {
        Image("DotMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct DotConversationShortcut {
    let hostName: String
    let hasNewReply: Bool
    let open: () -> Void
}

extension AppStore {
    /// Keep the same sheet through suspension and a retryable Keychain restore.
    var dotPresentationHost: HostScope? {
        guard !requiresRePairing,
              isConfigured || (isCredentialMemorySuspended && canEnterWorkbench) || needsStartupCredentialRecovery
        else { return nil }
        return activeHostScope
    }
}

/// Scope requests to one foreground credential lifetime. Never retain a token in the sheet.
@MainActor
struct DotConnection: DotConversationServing {
    let scope: ConnectionProbeScope
    private let store: AppStore

    init?(_ store: AppStore, host: HostScope, phase: ScenePhase) {
        guard phase == .active, store.activeHostScope == host, store.isConfigured,
              !store.isCredentialMemorySuspended, !store.requiresRePairing else { return nil }
        self.store = store
        scope = ConnectionProbeScope(store)
    }

    var isCurrent: Bool { scope.canVerify(store) }

    private func client() throws -> AgentAPIClient {
        guard !Task.isCancelled, isCurrent else { throw CancellationError() }
        return try store.client()
    }

    func dotStatus() async throws -> DotAvailability {
        try await client().dotStatus()
    }

    func dotSnapshot() async throws -> DotSnapshot {
        try await client().dotSnapshot()
    }

    func sendDotMessage(conversationID: String, clientID: String, text: String) async throws -> DotSnapshot {
        try await client().sendDotMessage(conversationID: conversationID, clientID: clientID, text: text)
    }
}

/// Only the open chat fetches message bodies. Each layout mounts one launcher per host.
struct DotConversationLauncher<Content: View>: View {
    let host: HostScope
    @ViewBuilder let content: (DotConversationShortcut?) -> Content

    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.scenePhase) private var phase
    @State private var availability: DotAvailability?
    @State private var seenReply: String?
    @State private var presented = false

    private var hostName: String {
        let name = appStore.connectionProfileSettingsModel.current?.standaloneName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? L10n.text("ui.current_mac")
    }

    private var shortcut: DotConversationShortcut? {
        guard let availability, availability.enabled else { return nil }
        return DotConversationShortcut(
            hostName: hostName,
            hasNewReply: availability.latestReplyId.map { $0 != seenReply } ?? false,
            open: { presented = true }
        )
    }

    var body: some View {
        let connection = presented ? nil : DotConnection(appStore, host: host, phase: phase)
        content(shortcut)
            .sheet(isPresented: $presented) {
                DotConversationView(host: host, hostName: hostName) { latest in
                    seenReply = latest
                    // The launcher pauses polling while the conversation is visible.
                    availability?.latestReplyId = latest
                }
                .environmentObject(themeStore)
            }
            .task(id: connection?.scope) {
                guard let connection else { return }
                while !Task.isCancelled && connection.isCurrent {
                    do {
                        let info = try await connection.dotStatus()
                        guard !Task.isCancelled, connection.isCurrent else { return }
                        if availability != info { availability = info }
                        if !info.enabled { return }
                    } catch AgentAPIError.server(let status, _) where status == 404 || status == 405 {
                        guard !Task.isCancelled, connection.isCurrent else { return }
                        availability = nil
                        return
                    } catch {
                        if isCredentialInvalidatingError(error) { return }
                    }
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                }
            }
    }
}

struct DotConversationEntry: View {
    let host: HostScope
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        DotConversationLauncher(host: host) { shortcut in
            VStack(spacing: 0) {
                if let shortcut {
                    Button(action: shortcut.open) {
                        HStack(spacing: 12) {
                            DotMark(size: 24)
                                .foregroundStyle(tokens.accentText)
                                .frame(width: 30, height: 30)
                            Text(L10n.text("ui.dot_title")).font(.body.weight(.semibold))
                            if shortcut.hasNewReply {
                                Text(L10n.text("ui.dot_new_reply"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(tokens.accentText)
                            }
                            Spacer(minLength: 2)
                            Text(verbatim: shortcut.hostName).font(.subheadline).lineLimit(1)
                                .foregroundStyle(tokens.secondaryText)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(tokens.secondaryText)
                        }
                        .foregroundStyle(tokens.primaryText)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("dot.open")
                    Divider().padding(.leading, 60)
                }
            }
        }
    }
}
