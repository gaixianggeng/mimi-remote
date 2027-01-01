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

protocol DotConversationServing {
    func dotSnapshot() async throws -> DotSnapshot
    func sendDotMessage(conversationID: String, clientID: String, text: String) async throws -> DotSnapshot
}

extension AgentAPIClient: DotConversationServing {}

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
    @ObservationIgnored private var readGeneration = 0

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
        readGeneration += 1
        refreshing = false
        needsRefresh = true
    }

    func refresh(using client: any DotConversationServing) async {
        guard !refreshing, !sending, !Task.isCancelled else { return }
        readGeneration += 1
        let generation = readGeneration
        refreshing = true
        defer { if generation == readGeneration { refreshing = false } }
        do {
            let result = try await client.dotSnapshot()
            guard generation == readGeneration, !Task.isCancelled else { return }
            accept(result)
        } catch {
            guard generation == readGeneration, !Task.isCancelled else { return }
            networkProblem = Self.problem(for: error)
        }
    }

    func send(using client: any DotConversationServing) async {
        guard canSend, let conversationID = snapshot?.conversationId, !Task.isCancelled else { return }
        let attempt: Attempt
        if let pending, pending.conversationID == conversationID, pending.text == trimmed {
            // A timed-out POST may already have succeeded. Only an explicit retry reuses this ID.
            attempt = pending
        } else {
            attempt = Attempt(conversationID: conversationID, clientID: UUID().uuidString, text: trimmed)
        }
        readGeneration += 1
        refreshing = false
        sending = true
        pending = attempt
        defer { sending = false }
        do {
            let result = try await client.sendDotMessage(
                conversationID: attempt.conversationID, clientID: attempt.clientID, text: attempt.text
            )
            guard !Task.isCancelled else { return }
            accept(result)
        } catch {
            guard !Task.isCancelled else { return }
            networkProblem = Self.problem(for: error)
            await reconcileAfterError(using: client)
        }
    }

    private func reconcileAfterError(using client: any DotConversationServing) async {
        // This read is still inside the send operation. Do not replay the POST from polling.
        guard let result = try? await client.dotSnapshot(), !Task.isCancelled else { return }
        accept(result)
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
