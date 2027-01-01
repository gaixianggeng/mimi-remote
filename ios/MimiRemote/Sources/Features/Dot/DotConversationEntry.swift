import SwiftUI

struct DotAvailability: Decodable, Equatable {
    let enabled: Bool
    let conversationId: String?
    let latestReplyId: String?
}

/// Probe just the availability and last reply ID. Only the open chat fetches message bodies.
struct DotConversationEntry: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme
    @State private var availability: DotAvailability?
    @State private var seenReply: String?
    @State private var presented = false

    private var hostName: String {
        let name = appStore.connectionProfileSettingsModel.current?.standaloneName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? L10n.text("ui.current_mac")
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        VStack(spacing: 0) {
            if let state = availability, state.enabled {
                Button { presented = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.body)
                            .foregroundStyle(tokens.accentText)
                            .frame(width: 30, height: 30)
                            .accessibilityHidden(true)
                        Text(L10n.text("ui.dot_title")).font(.body.weight(.semibold))
                        if let latest = state.latestReplyId, latest != seenReply {
                            Text(L10n.text("ui.dot_new_reply"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(tokens.accentText)
                        }
                        Spacer(minLength: 2)
                        Text(verbatim: hostName).font(.subheadline).lineLimit(1)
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
        .sheet(isPresented: $presented) {
            if let client = try? appStore.client() {
                DotConversationView(hostName: hostName, client: client) { seenReply = $0 }
                    .environmentObject(themeStore)
            }
        }
        .task(id: phase) {
            guard phase == .active, let client = try? appStore.client() else { return }
            while !Task.isCancelled {
                if !presented {
                    do {
                        let info = try await client.dotStatus()
                        guard !Task.isCancelled else { return }
                        if availability != info { availability = info }
                        if !info.enabled { return }
                    } catch AgentAPIError.server(let status, _) where status == 404 || status == 405 {
                        availability = nil
                        return
                    } catch {
                        if isCredentialInvalidatingError(error) { return }
                    }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
}
