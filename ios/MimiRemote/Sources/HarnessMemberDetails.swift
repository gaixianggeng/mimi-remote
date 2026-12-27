import SwiftUI

struct HarnessMemberDetails: View {
    @EnvironmentObject private var sessions: SessionStore
    @Environment(\.scenePhase) private var scenePhase
    let member: SessionContextSubagent
    let parent: SessionID
    @ObservedObject var context: SessionContextStore
    @ObservedObject var app: AppStore

    private struct Selection: Hashable {
        let address: HarnessMemberAddress
        let owner: HarnessMemberOwner
    }

    private var selection: Selection? {
        guard scenePhase != .background, sessions.selectedSessionID == parent,
              sessions.selectedSession?.runtimeProvider == "deepseek",
              sessions.isNativeHarnessDirectoryEnabled, !sessions.isAppInBackground,
              let bundle = app.activeRuntimeBundle, bundle.harness != nil,
              let address = member.harnessAddress, address.parent == parent,
              address.child == member.id, member.parentThreadID == parent else { return nil }
        let owner = HarnessMemberOwner(host: app.activeHostScope, bundle: ObjectIdentifier(bundle))
        guard context.permitsMemberRead(address, owner: owner) else { return nil }
        return Selection(address: address, owner: owner)
    }

    private struct Request: Hashable {
        let selection: Selection?
        let attempt: Int
    }

    @State private var reader: HarnessMemberReader?
    @State private var opened: Selection?
    @State private var loading = false
    @State private var retry = 0

    var body: some View {
        let selected = selection
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let task = member.assignment { Text(task) }
                if let activity = member.statusMessage { Text(activity).foregroundStyle(.secondary) }
                if let selected, selected == opened, let reader {
                    HarnessMemberTranscript(reader: reader) { retry += 1 }
                } else if loading && selected != nil {
                    ProgressView(L10n.text("ui.loading"))
                } else {
                    HarnessMemberFallback { retry += 1 }
                }
            }
            .padding()
        }
        .accessibilityIdentifier("subagent.memberDetails")
        .task(id: Request(selection: selected, attempt: retry)) {
            await open(selected)
        }
        .onDisappear { reader?.stop() }
    }

    private func open(_ target: Selection?) async {
        guard !Task.isCancelled else { return }
        reader?.stop()
        reader = nil
        opened = nil
        loading = true
        guard let target, selection == target, let bundle = app.activeRuntimeBundle,
              let config = try? await bundle.currentConfiguration(), !Task.isCancelled,
              selection == target, (try? AppServerRuntimeBundle.nativeHarnessIsConfigured(in: config)) == true,
              AppServerRuntimeBundle.nativeHarnessChannel(in: config)?.capabilities?["member_read"] == true,
              let observer = bundle.harness?.makeMemberReader() else {
            if !Task.isCancelled { loading = false }
            return
        }
        opened = target
        reader = observer
        loading = false
        await observer.follow(target.address) { selection == target }
        // A refusal may mean the directory or parent catalog has changed.
        // Recheck once, without reopening the denied stream or a different selection.
        if observer.needsParentRefresh, !Task.isCancelled, reader === observer, selection == target {
            sessions.recheckHarnessParent(parent)
        }
    }
}

private struct HarnessMemberTranscript: View {
    @ObservedObject var reader: HarnessMemberReader
    let retry: () -> Void

    var body: some View {
        switch reader.phase {
        case .loading:
            ProgressView(L10n.text("ui.loading"))
        case .unavailable:
            HarnessMemberFallback(retry: retry)
        case .following:
            if reader.hasMore {
                Button(action: reader.earlier) {
                    Label(L10n.text("ui.turn_progress_earlier_activity"), systemImage: "chevron.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(reader.paging)
            }
            if reader.activities.isEmpty {
                Label(L10n.text("ui.sub_agent_no_activity"), systemImage: "clock")
                    .foregroundStyle(.secondary)
            }
            ForEach(reader.activities) { HarnessMemberActivityRow(row: $0) }
        }
    }
}

struct HarnessMemberActivityRow: View {
    let row: HarnessMemberActivity

    private var title: (String, String) {
        switch row.kind {
        case "turn/start": return (L10n.text("ui.turn_progress_turn_started"), "play.circle")
        case "turn/end": return (L10n.text("ui.turn_progress_turn_ended"), "stop.circle")
        case "tool/call": return (L10n.text("ui.turn_progress_tool_started"), "wrench.and.screwdriver")
        case "tool/result": return (L10n.text("ui.turn_progress_tool_returned"), "arrow.turn.down.left")
        default: return (L10n.text("ui.turn_progress_member_reply"), "text.bubble")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title.0, systemImage: title.1)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            if let text = row.text {
                Text(verbatim: text).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct HarnessMemberFallback: View {
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L10n.text("ui.turn_progress_summary_only"), systemImage: "lock")
                .foregroundStyle(.secondary)
            Button(action: retry) {
                Text(L10n.text("ui.retry"))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
    }
}
