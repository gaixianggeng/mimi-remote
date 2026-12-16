import SwiftUI

struct DesktopQueueContainer<Actions: View>: View {
    @EnvironmentObject private var store: SessionStore
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        let lease = store.desktopQueueLease
        Group {
            if let lease, let state = store.desktopQueues[lease], state.available {
                DesktopQueueComposer(
                    state: state,
                    onEdit: { store.updateDesktopText($0, for: lease) },
                    onSend: { Task { await store.sendDesktopText(for: lease) } },
                    onCheck: {
                        guard let id = state.pendingID else { return }
                        Task { await store.checkDesktopQueue(for: lease, id: id) }
                    },
                    actions: {
                        if let id = state.pendingID, state.delivery == .unconfirmed {
                            Button(L10n.text("ui.desktop_queue_dismiss")) {
                                store.dismissUnconfirmedDesktopText(for: lease, id: id)
                            }
                            .font(.footnote)
                            .frame(minHeight: 44)
                        }
                        actions()
                    }
                )
                .id(lease)
                .task(id: state.isSending ? nil : state.pendingID) {
                    guard !state.isSending, let id = state.pendingID else { return }
                    await store.watchDesktopQueue(for: lease, id: id)
                }
            } else {
                actions()
            }
        }
        .task(id: lease) {
            if let lease { await store.prepareDesktopQueue(for: lease) }
        }
    }
}

struct DesktopQueueComposer<Actions: View>: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var expanded = false
    @FocusState private var focused: Bool
    let state: DesktopQueueState
    let onEdit: (String) -> Void
    let onSend: () -> Void
    let onCheck: () -> Void
    @ViewBuilder let actions: () -> Actions

    private var status: String {
        switch state.delivery {
        case .queued: L10n.text("ui.desktop_queue_pending")
        case .started: L10n.text("ui.desktop_queue_started")
        case .unconfirmed: L10n.text("ui.desktop_queue_uncertain")
        case .rejected: L10n.text("ui.desktop_queue_rejected")
        case .unsupported: L10n.text("ui.desktop_queue_unsupported")
        case nil: state.isSending ? L10n.text("ui.desktop_queue_sending") : L10n.text("ui.desktop_queue_hint")
        }
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let pending = state.pendingID != nil
        VStack(spacing: 6) {
            if expanded { actions() }
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "desktopcomputer")
                    Text(status)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("desktopQueue.status")
                    Spacer(minLength: 0)
                    Button {
                        focused = false
                        expanded.toggle()
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "ellipsis")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(L10n.text("ui.desktop_queue_options"))
                    .accessibilityIdentifier("desktopQueue.options")
                }
                .foregroundStyle(tokens.writerConflictBodyText)
                Divider()
                HStack(alignment: .bottom, spacing: 8) {
                    if pending {
                        Text(state.text)
                            .lineLimit(3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        if state.isSending {
                            ProgressView().frame(width: 44, height: 44)
                        } else {
                            Button(action: onCheck) {
                                Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel(L10n.text("ui.desktop_queue_check"))
                            .accessibilityIdentifier("desktopQueue.check")
                        }
                    } else {
                        TextField(
                            L10n.text("ui.desktop_queue_placeholder"),
                            text: Binding(get: { state.text }, set: onEdit),
                            axis: .vertical
                        )
                        .focused($focused)
                        .lineLimit(1...5)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("desktopQueue.input")
                        Button {
                            focused = false
                            onSend()
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.body.bold())
                                .foregroundStyle(tokens.writerConflictPrimaryActionForeground)
                                .frame(width: 34, height: 34)
                                .background(tokens.primaryAction, in: Circle())
                                .opacity(state.canSend ? 1 : 0.4)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(L10n.text("ui.desktop_queue_send"))
                        .accessibilityIdentifier("desktopQueue.send")
                        .disabled(!state.canSend)
                    }
                }
                .foregroundStyle(tokens.primaryText)
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}
