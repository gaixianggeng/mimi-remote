import Foundation
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class FileUploadStoreTests: XCTestCase {
    func testConnectionResetCancelsPendingUploadAndDropsOldHostCompletion() async throws {
        let suiteName = "FileUploadStoreTests.ConnectionReset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingFileUploadURLProtocol.self]
        let uploadStore = FileUploadStore(session: URLSession(configuration: configuration))
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations())
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            fileUploadStore: uploadStore
        )

        let sourceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileUploadStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        let sourceURL = sourceDirectory.appendingPathComponent("notes.txt")
        try Data("old host upload".utf8).write(to: sourceURL, options: .atomic)

        let scope = ComposerDraftScopeKey.session("same-session-id")
        var completionCount = 0
        uploadStore.start(
            selectedURL: sourceURL,
            targetScope: scope,
            endpoint: "http://127.0.0.1:8787",
            token: "old-host-token"
        ) { _, _ in
            completionCount += 1
        }

        let reachedUploading = await waitUntil {
            uploadStore.jobs.contains { $0.phase == .uploading }
        }
        XCTAssertTrue(reachedUploading)

        // 模拟旧主机已有一次完成事件；切换连接必须连同在途上传一起清空。
        sessionStore.storeCompletedFileUpload(makeAttachment(), for: scope)
        XCTAssertNotNil(sessionStore.latestFileUploadCompletion)
        XCTAssertFalse(sessionStore.composerDraft(for: scope).attachments.isEmpty)

        sessionStore.clearConnectionData()

        XCTAssertTrue(uploadStore.jobs.isEmpty)
        XCTAssertNil(sessionStore.latestFileUploadCompletion)
        XCTAssertTrue(sessionStore.composerDraft(for: scope).attachments.isEmpty)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(completionCount, 0)
    }

    private func waitUntil(
        attempts: Int = 200,
        condition: () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func makeAttachment() -> UploadedFileAttachment {
        UploadedFileAttachment(
            uploadID: "old-host-upload",
            name: "notes.txt",
            contentType: "text/plain; charset=utf-8",
            size: 15,
            sha256: String(repeating: "a", count: 64),
            downloadPath: "/api/file-uploads/old-host-upload",
            createdAt: Date(timeIntervalSince1970: 1),
            expiresAt: Date(timeIntervalSince1970: 2),
            extractedText: "old host upload",
            pageImageDataURLs: []
        )
    }

    /// 电脑端拒收文件本身时要提示换文件，且不能提供必然再失败的原地重试。
    func testRejectedFileTellsUserToChooseAnotherFileAndCannotRetry() {
        let tooLarge = FileUploadStore.uploadFailure(for: AgentAPIError.server(status: 413, message: "文件不能超过 20 MiB"))
        XCTAssertEqual(tooLarge.message, L10n.text("ui.file_upload_too_large"))
        XCTAssertFalse(tooLarge.canRetry)

        let unsupported = FileUploadStore.uploadFailure(
            for: AgentAPIError.server(status: 415, message: "不支持该文件类型：仅支持 PDF、文本和常见源码文件")
        )
        XCTAssertEqual(unsupported.message, L10n.text("ui.file_upload_unsupported"))
        XCTAssertFalse(unsupported.canRetry)

        let offline = FileUploadStore.uploadFailure(for: URLError(.notConnectedToInternet))
        XCTAssertEqual(offline.message, UserFacingError(URLError(.notConnectedToInternet)).message)
        XCTAssertTrue(offline.canRetry, "网络失败仍可原地重试")
    }

    func testOlderHostRejectionShowsRecoveryOnCompactWidth() async throws {
        let store = FileUploadStore { _, _, _, _, _ in
            throw AgentAPIError.server(status: 415, message: "unsupported")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            store.cancelAll()
            try? FileManager.default.removeItem(at: directory)
        }
        let source = directory.appendingPathComponent("build.log")
        try Data("Build finished".utf8).write(to: source)
        let scope = ComposerDraftScopeKey.session("compact")
        store.start(selectedURL: source, targetScope: scope, endpoint: "", token: "") { _, _ in
            XCTFail("An upload rejected by the host must not enter the draft")
        }
        let failed = await waitUntil { store.jobs.first?.phase == .failed }
        XCTAssertTrue(failed)
        XCTAssertEqual(store.jobs.first?.errorMessage, L10n.text("ui.file_upload_unsupported"))
        XCTAssertEqual(store.jobs.first?.canRetry, false)

        let view = FileUploadJobsStrip(store: store, scope: scope)
            .environmentObject(ThemeStore())
            .frame(width: 320)
        let image = try XCTUnwrap(ImageRenderer(content: view).uiImage)
        let attachment = XCTAttachment(image: image)
        attachment.name = "file-upload-compact"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLateProgressCallbackDoesNotResurrectFailedJobOrCorruptRetry() async throws {
        let controller = ControlledUploadExecutor()
        let uploadStore = FileUploadStore(uploadExecutor: { file, endpoint, token, idempotencyKey, progress in
            try await controller.upload(
                file: file,
                endpoint: endpoint,
                token: token,
                idempotencyKey: idempotencyKey,
                progress: progress
            )
        })

        let sourceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileUploadStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        let sourceURL = sourceDirectory.appendingPathComponent("report.txt")
        try Data("attempt fenced upload".utf8).write(to: sourceURL, options: .atomic)

        let scope = ComposerDraftScopeKey.session("upload-fence-session")
        var completedAttachments: [UploadedFileAttachment] = []
        uploadStore.start(
            selectedURL: sourceURL,
            targetScope: scope,
            endpoint: "http://127.0.0.1:8787",
            token: "test-token"
        ) { attachment, _ in
            completedAttachments.append(attachment)
        }

        let attempt1Progress = await controller.waitForAttempt(1)
        attempt1Progress(0.3)
        let reachedAttempt1Progress = await waitUntil {
            uploadStore.jobs.first?.phase == .uploading && uploadStore.jobs.first?.progress == 0.3
        }
        XCTAssertTrue(reachedAttempt1Progress)

        await controller.finishAttempt(1, with: .failure(URLError(.networkConnectionLost)))
        let reachedFailed = await waitUntil {
            uploadStore.jobs.first?.phase == .failed
        }
        XCTAssertTrue(reachedFailed)
        let jobID = try XCTUnwrap(uploadStore.jobs.first?.id)
        XCTAssertEqual(uploadStore.jobs.first?.canRetry, true)

        // Late MainActor progress Task from failed attempt 1 must not flip phase back to .uploading.
        attempt1Progress(0.8)
        for _ in 0..<5 {
            await Task.yield()
        }
        XCTAssertEqual(uploadStore.jobs.first?.phase, .failed)
        XCTAssertEqual(uploadStore.jobs.first?.canRetry, true)
        XCTAssertEqual(uploadStore.jobs.first?.progress, 0.3)

        // Because the job stayed .failed, retry(id:) must be accepted and start attempt 2.
        uploadStore.retry(id: jobID)
        let attempt2Progress = await controller.waitForAttempt(2)
        attempt2Progress(0.15)
        let reachedAttempt2Progress = await waitUntil {
            uploadStore.jobs.first?.phase == .uploading && uploadStore.jobs.first?.progress == 0.15
        }
        XCTAssertTrue(reachedAttempt2Progress)

        // A delayed callback from attempt 1 must not overwrite attempt 2's progress either.
        attempt1Progress(0.95)
        for _ in 0..<5 {
            await Task.yield()
        }
        XCTAssertEqual(uploadStore.jobs.first?.phase, .uploading)
        XCTAssertEqual(uploadStore.jobs.first?.progress, 0.15)

        await controller.finishAttempt(2, with: .success(FileUploadResponse(
            uploadID: "upload-2",
            name: "report.txt",
            contentType: "text/plain; charset=utf-8",
            size: 21,
            sha256: String(repeating: "b", count: 64),
            createdAt: Date(timeIntervalSince1970: 10),
            expiresAt: Date(timeIntervalSince1970: 20),
            downloadPath: "/api/file-uploads/upload-2",
            previewText: nil
        )))
        let finished = await waitUntil {
            uploadStore.jobs.isEmpty
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(completedAttachments.map(\.uploadID), ["upload-2"])
    }
}

private actor ControlledUploadExecutor {
    private var attemptCount = 0
    private var progressHandlers: [Int: @Sendable (Double) -> Void] = [:]
    private var attemptWaiters: [Int: [CheckedContinuation<@Sendable (Double) -> Void, Never>]] = [:]
    private var completions: [Int: CheckedContinuation<FileUploadResponse, Error>] = [:]
    private var queuedResults: [Int: Result<FileUploadResponse, Error>] = [:]

    func upload(
        file: PreparedFileUpload,
        endpoint: String,
        token: String,
        idempotencyKey: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> FileUploadResponse {
        attemptCount += 1
        let attempt = attemptCount
        progressHandlers[attempt] = progress
        let waiters = attemptWaiters.removeValue(forKey: attempt) ?? []
        for waiter in waiters {
            waiter.resume(returning: progress)
        }
        if let result = queuedResults.removeValue(forKey: attempt) {
            return try result.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            completions[attempt] = continuation
        }
    }

    func waitForAttempt(_ attempt: Int) async -> @Sendable (Double) -> Void {
        if let handler = progressHandlers[attempt] {
            return handler
        }
        return await withCheckedContinuation { continuation in
            attemptWaiters[attempt, default: []].append(continuation)
        }
    }

    func finishAttempt(_ attempt: Int, with result: Result<FileUploadResponse, Error>) {
        if let continuation = completions.removeValue(forKey: attempt) {
            continuation.resume(with: result)
        } else {
            queuedResults[attempt] = result
        }
    }
}

private final class HangingFileUploadURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        // 故意保持请求在途，直到 SessionStore 的主机切换路径主动取消。
    }

    override func stopLoading() {}
}
