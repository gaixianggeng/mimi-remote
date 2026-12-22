import Foundation

extension A2UIDocument {
    static let suffix = ".a2ui.jsonl"

    /// Resolve a link lexically on the remote POSIX host. Never resolve it against
    /// the phone's filesystem, or treat another project on the same host as a match.
    static func reference(_ destination: String, workspace: String?) -> ConversationFileReference? {
        guard let workspace, destination.utf8.count <= 4_096, !destination.hasPrefix("//"),
              let url = URLComponents(string: destination),
              url.scheme == nil || url.scheme == "file", url.host?.isEmpty != false,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              !url.path.hasPrefix("~"), !url.path.hasPrefix("//") else { return nil }
        var path = url.path
        if !path.hasPrefix("/") {
            guard url.scheme == nil else { return nil }
            path = (workspace.hasSuffix("/") ? workspace : workspace + "/") + path
        }
        let parts = path.split(separator: "/").filter { $0 != "." }
        let normalized = "/" + parts.joined(separator: "/")
        guard path.hasPrefix("/"), path.lowercased().hasSuffix(suffix), permits(normalized, workspace: workspace),
              let name = parts.last, name.count > suffix.count else { return nil }
        return ConversationFileReference(path: normalized, name: String(name))
    }

    static func permits(_ path: String, workspace: String?) -> Bool {
        ProjectArtifactPath.permits(path, workspace: workspace, suffix: suffix)
    }

    static func read(_ response: FileReadResponse, expectedPath: String) throws -> A2UISurface? {
        // The gateway reports the resolved file. Decline aliases to another document.
        guard response.path.utf8.elementsEqual(expectedPath.utf8) else { throw Failure.unsupported }
        guard response.size <= byteLimit, response.contentBase64.utf8.count <= (byteLimit + 2) / 3 * 4 else {
            throw Failure.limit
        }
        guard response.size > 0, let bytes = Data(base64Encoded: response.contentBase64),
              bytes.count == response.size else { throw Failure.malformed }
        return try decode(bytes)
    }
}

extension SessionStore {
    func readA2UI(_ request: HTMLPreviewRequest) async throws -> A2UISurface? {
        guard canDisplayHTML(request), case .controls(let file) = request.artifact else {
            throw HTMLPreviewFailure.unavailable
        }
        let lease = try captureWorkspaceHostLease()
        let response: FileReadResponse
        do {
            response = try await lease.client.readFile(path: file.path, maxBytes: A2UIDocument.byteLimit)
        } catch AgentAPIError.server(status: 413, _) {
            throw A2UIDocument.Failure.limit
        }
        try requireCurrentWorkspaceHost(lease)
        try Task.checkCancellation()
        let parsed = try await Task.detached(priority: .userInitiated) {
            try A2UIDocument.read(response, expectedPath: file.path)
        }.value
        try Task.checkCancellation()
        try requireCurrentWorkspaceHost(lease)
        guard canDisplayHTML(request) else { throw CancellationError() }
        return parsed
    }
}
