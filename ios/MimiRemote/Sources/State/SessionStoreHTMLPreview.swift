import CryptoKit
import Foundation

struct HTMLPreviewDocument: Sendable {
    static let maximumSize = 2 * 1_024 * 1_024
    let bytes: Data
    let version: String

    init(bytes: Data) throws {
        guard !bytes.isEmpty else { throw HTMLPreviewFailure.invalid }
        guard bytes.count <= Self.maximumSize else { throw HTMLPreviewFailure.tooLarge }
        self.bytes = bytes
        version = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    init(file: FileReadResponse) throws {
        guard file.size <= Self.maximumSize, file.contentBase64.utf8.count <= (Self.maximumSize + 2) / 3 * 4 else {
            throw HTMLPreviewFailure.tooLarge
        }
        guard let bytes = Data(base64Encoded: file.contentBase64), bytes.count == file.size else {
            throw HTMLPreviewFailure.invalid
        }
        try self.init(bytes: bytes)
    }
}

enum HTMLPreviewFailure: LocalizedError {
    case unavailable, invalid, tooLarge, hostSizeLimit, dependency, rendering

    var allowsRetry: Bool {
        self != .tooLarge && self != .hostSizeLimit
    }

    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.text("ui.html_unavailable")
        case .invalid: L10n.text("ui.file_preview_content_is_invalid")
        case .tooLarge: L10n.text("ui.html_too_large")
        case .hostSizeLimit: L10n.text("ui.html_host_size_limit")
        case .dependency: L10n.text("ui.html_dependency")
        case .rendering: L10n.text("ui.html_render_failed")
        }
    }
}

/// Automatic previews are limited to named files in the currently selected POSIX workspace.
enum ProjectArtifactPath {
    static func permits(_ path: String, workspace: String?, suffix: String) -> Bool {
        guard let workspace, workspace.hasPrefix("/"), !workspace.hasPrefix("//"),
              path.utf8.starts(with: (workspace.hasSuffix("/") ? workspace : workspace + "/").utf8),
              path.lowercased().hasSuffix(suffix), path.utf8.count <= 4_096,
              !path.contains("\\"), !path.contains("//"),
              path.unicodeScalars.allSatisfy({
                  !$0.properties.isBidiControl && !CharacterSet.controlCharacters.contains($0)
                      && !CharacterSet.newlines.contains($0)
              }) else { return false }
        return !path.split(separator: "/").contains { $0 == ".." || $0 == "." }
    }
}

extension SessionStore {
    var htmlPreviewScope: HTMLPreviewScope {
        let session = selectedSession
        let provider = ConversationTimelineProvider(runtimeProvider: session?.runtimeProvider ?? session?.source)
        return HTMLPreviewScope(
            selection: currentSelectionLease(), provider: provider, workspace: session?.dir,
            socketGeneration: webSocketConnectionGeneration,
            credentialGeneration: appStore.credentialLifecycleGeneration,
            allowsVisualization: provider == .codex && appStore.allowsCodexHTMLPreview,
            available: session != nil && !isConnectionSwitchInProgress && connectionTermination == nil
                && appStore.connectionTermination == nil && !appStore.requiresRePairing
        )
    }

    func canDisplayHTML(_ request: HTMLPreviewRequest) -> Bool {
        request.scope == htmlPreviewScope && request.scope.permits(request.artifact)
            && isSelectionLeaseCurrent(request.selection)
            && isSessionActionHostCurrent(request.selection.hostScope)
            && selectedSession?.id == request.selection.sessionID
    }

    /// Interactive documents remain in memory. Quick Look retains its own file-copy lifecycle.
    func readHTML(_ request: HTMLPreviewRequest, automatic: Bool = false) async throws -> HTMLPreviewDocument {
        guard canDisplayHTML(request), let session = selectedSession else { throw HTMLPreviewFailure.unavailable }
        let document: HTMLPreviewDocument
        switch request.artifact {
        case .file(let file, _):
            guard file.path.lowercased().hasSuffix(".html") else { throw HTMLPreviewFailure.invalid }
            if automatic, !ProjectArtifactPath.permits(file.path, workspace: request.scope.workspace, suffix: ".html") {
                throw HTMLPreviewFailure.unavailable
            }
            let lease = try captureWorkspaceHostLease()
            let response: FileReadResponse
            do {
                response = try await lease.client.readFile(path: file.path, maxBytes: HTMLPreviewDocument.maximumSize)
            } catch AgentAPIError.server(status: 413, _) {
                throw HTMLPreviewFailure.tooLarge
            }
            try requireCurrentWorkspaceHost(lease)
            if automatic, !response.path.utf8.elementsEqual(file.path.utf8) { throw HTMLPreviewFailure.unavailable }
            document = try await Task.detached(priority: .userInitiated) {
                try HTMLPreviewDocument(file: response)
            }.value
        case .visualization(let item, let blockID):
            document = try await clientFactory().readHTMLVisualization(sessionID: session.id, item: item, blockID: blockID)
        }
        guard canDisplayHTML(request) else { throw CancellationError() }
        return document
    }
}

extension AppStore {
    var allowsCodexHTMLPreview: Bool {
        activeHostState.capabilityNegotiation.decision(for: "interactive_artifact_v1") == .enabled
    }
}
