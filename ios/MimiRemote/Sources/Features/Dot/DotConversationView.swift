import SwiftUI

struct DotConversationView: View {
    let host: HostScope
    let hostName: String
    let onRead: (String) -> Void

    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model = DotConversationModel()
    @State private var manualRequest: Task<Void, Never>?
    @State private var nearBottom = true
    @State private var unread = false
    @State private var confirmDiscard = false

    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }
    private var messages: [DotMessage] { model.snapshot?.messages ?? [] }

    var body: some View {
        let connection = DotConnection(appStore, host: host, phase: scenePhase)
        NavigationStack {
            VStack(spacing: 0) {
                if let issue = model.problem { notice(issue, connection: connection) }
                if messages.isEmpty {
                    introduction
                } else {
                    GeometryReader { geometry in
                        transcript(ConversationLayout(containerWidth: geometry.size.width, horizontalSizeClass: sizeClass))
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer(connection: connection) }
            .background(tokens.background.ignoresSafeArea())
            .foregroundStyle(tokens.primaryText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.close")) {
                        if model.trimmed.isEmpty { dismiss() } else { confirmDiscard = true }
                    }
                    .disabled(model.sending)
                    .accessibilityIdentifier("dot.close")
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(L10n.text("ui.dot_title")).font(.headline)
                        Text(verbatim: hostName).font(.caption).foregroundStyle(tokens.secondaryText).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .confirmationDialog(L10n.text("ui.dot_discard_prompt"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button(L10n.text("ui.dot_discard"), role: .destructive) { dismiss() }
                Button(L10n.text("ui.cancel"), role: .cancel) {}
            }
        }
        .tint(tokens.accentText)
        .interactiveDismissDisabled(model.sending || !model.trimmed.isEmpty)
        .task(id: connection?.scope) {
            guard !Task.isCancelled else { return }
            pauseRequests()
            guard let connection else { return }
            while !Task.isCancelled && connection.isCurrent {
                await model.refresh(using: connection)
                do { try await Task.sleep(for: .seconds(model.problem == nil ? 3 : 8)) }
                catch { return }
            }
        }
        .onChange(of: messages.last?.id) { _, _ in
            if nearBottom, let last = messages.last(where: { $0.role == .dot }) { onRead(last.id) }
        }
        .onChange(of: nearBottom) { _, visible in
            if visible, let last = messages.last(where: { $0.role == .dot }) { onRead(last.id) }
        }
        .onDisappear(perform: pauseRequests)
    }

    private func pauseRequests() {
        manualRequest?.cancel()
        manualRequest = nil
        model.pause()
    }

    private var introduction: some View {
        ScrollView {
            VStack(spacing: 12) {
                if model.snapshot == nil && model.problem == nil {
                    ProgressView(L10n.text("ui.loading"))
                } else {
                    DotMark(size: 44)
                        .foregroundStyle(tokens.accentText)
                    Text(L10n.text("ui.dot_intro")).font(.title3.weight(.semibold))
                    Text(L10n.text("ui.dot_intro_detail"))
                        .foregroundStyle(tokens.secondaryText)
                        .font(.callout)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func transcript(_ layout: ConversationLayout) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(messages) { message in
                        row(message, layout: layout).id(message.id)
                    }
                }
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 64
            } action: { _, atBottom in
                nearBottom = atBottom
                if atBottom { unread = false }
            }
            .onChange(of: messages.last?.id) { _, newID in
                guard let newID else { return }
                if nearBottom || messages.last?.role == .user {
                    proxy.scrollTo(newID, anchor: .bottom)
                } else {
                    unread = true
                }
            }
            .overlay(alignment: .bottom) {
                if unread, let last = messages.last {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                        unread = false
                    } label: {
                        Label(L10n.text("ui.dot_latest"), systemImage: "arrow.down")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func row(_ message: DotMessage, layout: ConversationLayout) -> some View {
        let mine = message.role == .user
        return VStack(alignment: mine ? .trailing : .leading, spacing: 5) {
            if !mine, let reference = message.inReplyTo,
               let question = messages.first(where: { $0.role == .user && $0.id == reference }),
               question.id != messages.last(where: { $0.role == .user })?.id {
                HStack(spacing: 6) {
                    Image(systemName: "arrowshape.turn.up.left").accessibilityHidden(true)
                    Text(verbatim: question.text).lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(tokens.secondaryText)
            }
            Text(verbatim: message.text)
                .textSelection(.enabled)
                .padding(.horizontal, mine ? 14 : 0)
                .padding(.vertical, mine ? 10 : 0)
                .background(mine ? tokens.userBubble : Color.clear, in: RoundedRectangle(cornerRadius: 18))
            HStack(spacing: 6) {
                if !mine { Text(L10n.text("ui.dot_title")).fontWeight(.semibold) }
                Text(message.createdAt, style: .time)
                if mine {
                    Text(statusLabel(message.status))
                        .foregroundStyle(message.status == .unknown ? tokens.warning : tokens.secondaryText)
                }
            }
            .font(.caption)
            .foregroundStyle(tokens.secondaryText)
        }
        .frame(maxWidth: mine ? layout.userBubbleMaxWidth : layout.assistantBubbleMaxWidth,
               alignment: mine ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .padding(layout.messageRowInsets)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dot.message")
    }

    private func composer(connection: DotConnection?) -> some View {
        @Bindable var state = model
        let canSend = connection != nil && model.canSend
        return VStack(spacing: 8) {
            if model.tooLong {
                Text(L10n.text("ui.dot_limit")).font(.footnote).foregroundStyle(tokens.warning)
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField(L10n.text("ui.dot_placeholder"), text: $state.draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.leading, 14)
                    .padding(.vertical, 11)
                    .accessibilityIdentifier("dot.input")
                Button {
                    guard model.canSend, let connection else { return }
                    manualRequest?.cancel()
                    manualRequest = Task { await model.send(using: connection) }
                } label: {
                    Group {
                        if model.sending {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.body.bold())
                                .foregroundStyle(canSend ? tokens.primaryActionForeground : tokens.secondaryText)
                                .frame(width: 34, height: 34)
                                .background(canSend ? tokens.primaryAction : tokens.border, in: Circle())
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel(L10n.text("ui.send"))
                .accessibilityIdentifier("dot.send")
            }
            .background(tokens.surface, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(tokens.border))
            Text(L10n.text("ui.dot_privacy"))
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(tokens.secondaryText)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(tokens.background)
    }

    private func notice(_ issue: DotConversationModel.Problem, connection: DotConnection?) -> some View {
        HStack(spacing: 12) {
            Text(problemLabel(issue))
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if issue == .changed {
                Button(L10n.text("ui.dot_keep_draft")) { model.confirmNewConversation() }
                    .frame(minHeight: 44)
            } else if issue != .unconfirmed {
                Button(L10n.text("ui.refresh")) {
                    guard let connection, !model.refreshing, !model.sending else { return }
                    manualRequest?.cancel()
                    manualRequest = Task { await model.refresh(using: connection) }
                }
                .frame(minHeight: 44)
                .disabled(connection == nil || model.refreshing || model.sending)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(tokens.warning.opacity(0.10))
        .accessibilityIdentifier("dot.notice")
    }

    private func statusLabel(_ status: DotMessage.Status) -> String {
        switch status {
        case .sending: L10n.text("ui.sending")
        case .delivered: L10n.text("ui.dot_delivered")
        case .read: L10n.text("ui.dot_read")
        case .replied: L10n.text("ui.dot_replied")
        case .unknown, .received: L10n.text("ui.dot_unknown")
        }
    }

    private func problemLabel(_ issue: DotConversationModel.Problem) -> String {
        switch issue {
        case .offline: L10n.text("ui.dot_offline")
        case .unavailable: L10n.text("ui.dot_unavailable")
        case .authentication: L10n.text("ui.dot_authentication")
        case .disconnected: L10n.text("ui.dot_disconnected")
        case .expired: L10n.text("ui.dot_expired")
        case .changed: L10n.text("ui.dot_changed")
        case .unconfirmed: L10n.text("ui.dot_unconfirmed")
        }
    }
}
