import Foundation
import Observation

struct DotSnapshot: Decodable, Equatable {
    enum State: String, Decodable { case ready, disconnected, expired }

    let state: State
    let conversationId: String
    let messages: [DotMessage]
}

struct DotMessage: Decodable, Equatable, Identifiable {
    enum Role: String, Decodable { case user, dot }
    enum Status: String, Decodable {
        case sending, delivered, read, replied, unknown, received
    }

    let id: String
    let role: Role
    let text: String
    let createdAt: Date
    let status: Status
    let inReplyTo: String?
}

@MainActor
protocol DotConversationServing {
    var isCurrent: Bool { get }
    func dotSnapshot() async throws -> DotSnapshot
    func sendDotMessage(conversationID: String, clientID: String, text: String) async throws -> DotSnapshot
}

/// One open sheet owns one draft. Never write messages, errors or the host credentials to disk.
@MainActor
@Observable
final class DotConversationModel {
    enum Problem: Equatable {
        case offline, unavailable, authentication, disconnected, expired, changed, unconfirmed
    }

    private struct Attempt {
        let conversationID: String
        let clientID: String
        let text: String
    }

    private(set) var snapshot: DotSnapshot?
    private(set) var sending = false
    private(set) var refreshing = false
    private var networkProblem: Problem?
    private var reviewDraft = false
    private var pending: Attempt?
    private var needsRefresh = true
    @ObservationIgnored private var requestGeneration = 0

    var draft = ""
    var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    var tooLong: Bool { trimmed.unicodeScalars.count > 4_000 }

    var problem: Problem? {
        if let networkProblem { return networkProblem }
        switch snapshot?.state {
        case .disconnected: return .disconnected
        case .expired: return .expired
        case .ready:
            if reviewDraft && !trimmed.isEmpty { return .changed }
            if pending != nil && !sending { return .unconfirmed }
            return nil
        case nil: return nil
        }
    }

    var canSend: Bool {
        snapshot?.state == .ready && !needsRefresh && !sending && networkProblem == nil
            && problem != .changed && !trimmed.isEmpty && !tooLong
    }

    func confirmNewConversation() {
        reviewDraft = false
    }

    func pause() {
        requestGeneration += 1
        refreshing = false
        sending = false
        needsRefresh = true
    }

    private func accepts(_ generation: Int, from client: any DotConversationServing) -> Bool {
        generation == requestGeneration && !Task.isCancelled && client.isCurrent
    }

    func refresh(using client: any DotConversationServing) async {
        guard !refreshing, !sending, !Task.isCancelled, client.isCurrent else { return }
        requestGeneration += 1
        let generation = requestGeneration
        refreshing = true
        defer { if generation == requestGeneration { refreshing = false } }
        do {
            let result = try await client.dotSnapshot()
            guard accepts(generation, from: client) else { return }
            accept(result)
        } catch {
            guard accepts(generation, from: client) else { return }
            networkProblem = Self.problem(for: error)
        }
    }

    func send(using client: any DotConversationServing) async {
        guard canSend, let conversationID = snapshot?.conversationId, !Task.isCancelled, client.isCurrent else { return }
        let attempt: Attempt
        if let pending, pending.conversationID == conversationID, pending.text == trimmed {
            // A timed-out POST may already have succeeded. Only an explicit retry reuses this ID.
            attempt = pending
        } else {
            attempt = Attempt(conversationID: conversationID, clientID: UUID().uuidString, text: trimmed)
        }
        requestGeneration += 1
        let generation = requestGeneration
        refreshing = false
        sending = true
        pending = attempt
        defer { if generation == requestGeneration { sending = false } }
        do {
            let result = try await client.sendDotMessage(
                conversationID: attempt.conversationID, clientID: attempt.clientID, text: attempt.text
            )
            guard accepts(generation, from: client) else { return }
            accept(result)
        } catch {
            guard accepts(generation, from: client) else { return }
            networkProblem = Self.problem(for: error)
            // Reconcile an uncertain POST without replaying it. Pause retires this read too.
            guard let result = try? await client.dotSnapshot(), accepts(generation, from: client) else { return }
            accept(result)
        }
    }

    private func accept(_ result: DotSnapshot) {
        if let snapshot, result.conversationId != snapshot.conversationId {
            reviewDraft = !trimmed.isEmpty
            pending = nil
        }
        if let pending, result.messages.contains(where: { $0.role == .user && $0.id == pending.clientID }) {
            if trimmed == pending.text { draft = "" }
            self.pending = nil
        }
        networkProblem = nil
        needsRefresh = false
        if snapshot != result { snapshot = result }
    }

    private static func problem(for error: Error) -> Problem {
        if isCredentialInvalidatingError(error) { return .authentication }
        if case AgentAPIError.server(let status, _) = error, status == 404 || status == 405 {
            return .unavailable
        }
        return .offline
    }
}
