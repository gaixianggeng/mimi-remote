import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

final class CameraAttachmentTests: XCTestCase {
    func testAvailabilityRequiresBothCameraAndAuthorization() {
        XCTAssertEqual(
            CameraAttachmentAvailability.resolve(
                isCameraAvailable: false,
                authorizationStatus: .authorized
            ),
            .unavailable
        )
        XCTAssertEqual(
            CameraAttachmentAvailability.resolve(
                isCameraAvailable: true,
                authorizationStatus: .authorized
            ),
            .ready
        )
        XCTAssertEqual(
            CameraAttachmentAvailability.resolve(
                isCameraAvailable: true,
                authorizationStatus: .notDetermined
            ),
            .needsAuthorization
        )
        XCTAssertEqual(
            CameraAttachmentAvailability.resolve(
                isCameraAvailable: true,
                authorizationStatus: .denied
            ),
            .denied
        )
        XCTAssertEqual(
            CameraAttachmentAvailability.resolve(
                isCameraAvailable: true,
                authorizationStatus: .restricted
            ),
            .restricted
        )
    }

    @MainActor
    func testCapturedImageReusesExistingAttachmentSizeLimits() throws {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: 2_400, height: 1_800),
            format: format
        ).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2_400, height: 1_800))
        }

        let cameraJPEG = try CameraCaptureImageEncoder.encode(image)
        let prepared = try ImageAttachmentEncoder.prepare(cameraJPEG)

        XCTAssertFalse(cameraJPEG.isEmpty)
        XCTAssertLessThanOrEqual(
            max(prepared.pixelWidth, prepared.pixelHeight),
            ImageAttachmentEncoder.maximumPixelDimension
        )
        XCTAssertLessThanOrEqual(
            prepared.encodedByteCount,
            ImageAttachmentEncoder.targetEncodedByteCount
        )
        XCTAssertTrue(prepared.dataURL.hasPrefix("data:image/jpeg;base64,"))
    }

    func testOnlyDeniedIssueOffersSettingsRecovery() {
        let scope = ComposerDraftScopeKey.none
        XCTAssertTrue(
            CameraAttachmentAccessIssue(kind: .denied, targetScope: scope).canOpenSettings
        )
        XCTAssertFalse(
            CameraAttachmentAccessIssue(kind: .restricted, targetScope: scope).canOpenSettings
        )
        XCTAssertFalse(
            CameraAttachmentAccessIssue(kind: .unavailable, targetScope: scope).canOpenSettings
        )
    }
}

@MainActor
extension CameraAttachmentTests {
    private func makeStore() -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
    }

    private func picture(_ color: UIColor) throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        return try XCTUnwrap(renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }.pngData())
    }

    func testSlowSecondPhotoCommitsInOrderOnlyToItsOriginalDraft() async throws {
        let store = makeStore()
        let a = ComposerDraftScopeKey.session("a")
        let b = ComposerDraftScopeKey.session("b")
        let photos = try [picture(.blue), picture(.red)]
        store.selectedSessionID = "a"
        store.appendComposerDraftText("before", to: a)
        let reachedSecond = expectation(description: "second image requested")
        var gate: CheckedContinuation<Void, Never>?
        let job = try XCTUnwrap(store.preparePickerImages(for: a, count: 2) { index in
            if index == 1 {
                await withCheckedContinuation { continuation in
                    gate = continuation
                    reachedSecond.fulfill()
                }
            }
            return photos[index]
        })
        XCTAssertTrue(store.photoPreparations.isPreparing(a))
        XCTAssertNil(store.preparePickerImages(for: a, count: 1) { _ in photos[0] })
        await fulfillment(of: [reachedSecond], timeout: 3)
        XCTAssertEqual(store.photoPreparations.status(for: a)?.processed, 1)
        XCTAssertTrue(store.composerDraft(for: a).attachments.isEmpty)
        store.appendComposerDraftText("during", to: a)
        store.selectedSessionID = "b"
        XCTAssertFalse(store.photoPreparations.isPreparing(b))
        gate?.resume()
        await job.value
        let expected = try photos.map { try ImageAttachmentEncoder.prepare($0).dataURL }
        XCTAssertEqual(store.composerDraft(for: a).attachments, expected.map { .image(url: $0, detail: .auto) })
        XCTAssertEqual(store.composerDraft(for: a).text, "before\n\nduring")
        XCTAssertEqual(store.composerDraft(for: b), .empty)
        XCTAssertNil(store.photoPreparations.status(for: a))
    }

    func testLateCameraCallbackCannotWriteAfterCancelOrHostReset() async throws {
        let data = try picture(.green)
        for reset in [false, true] {
            let store = makeStore()
            let scope = ComposerDraftScopeKey.session("same-id")
            let started = expectation(description: "image provider entered")
            var gate: CheckedContinuation<Void, Never>?
            let old = try XCTUnwrap(store.preparePickerImages(for: scope, count: 1) { _ in
                await withCheckedContinuation { continuation in
                    gate = continuation
                    started.fulfill()
                }
                return data
            })
            await fulfillment(of: [started], timeout: 3)
            if reset { store.clearConnectionData() } else { store.photoPreparations.cancel(scope) }
            XCTAssertFalse(store.photoPreparations.isPreparing(scope))
            store.appendComposerDraftText("next", to: scope)
            let replacement = try XCTUnwrap(store.preparePickerImages(for: scope, count: 1) { _ in Data() })
            gate?.resume()
            await old.value
            await replacement.value
            XCTAssertEqual(store.composerDraft(for: scope).text, "next")
            XCTAssertTrue(store.composerDraft(for: scope).attachments.isEmpty)
            XCTAssertNotNil(store.photoPreparations.status(for: scope)?.error)
            XCTAssertFalse(store.photoPreparations.isPreparing(scope))
        }
    }

    func testKeyboardCannotSendWhilePhotoIsLoadingAndPartialFailureKeepsSuccess() async throws {
        let project = makeProject(id: "sample")
        let running = makeSession(
            id: "photo-flow", projectID: project.id, title: "图片", status: "running",
            source: "codex", activeTurnID: "active"
        )
        let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
        let socket = MockWebSocketClient()
        let app = makeIsolatedAppStore()
        app.token = UUID().uuidString
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { socket }
        )
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        let scope = ComposerDraftScopeKey.session(running.id)
        store.appendComposerDraftText("保留这段文字", to: scope)
        let suite = "PhotoPreparation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = try picture(.purple)
        let (images, provider) = AsyncStream<Data>.makeStream()
        defer { provider.finish() }
        let job = try XCTUnwrap(store.preparePickerImages(for: scope, count: 2) { index in
            guard index == 0 else { return Data() }
            var iterator = images.makeAsyncIterator()
            return await iterator.next() ?? Data()
        })
        let host = UIHostingController(rootView: ComposerView(availableWidth: 374)
            .environmentObject(store)
            .environmentObject(store.conversationStore)
            .environmentObject(ThemeStore(defaults: defaults))
            .environment(\.phoneConversationKeyboardVisible, true)
            .environment(\.horizontalSizeClass, .compact)
            .defaultAppStorage(defaults)
            .frame(width: 374, height: 360))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 374, height: 360)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        func editor(in view: UIView) -> CommandSubmitTextView? {
            if let input = view as? CommandSubmitTextView { return input }
            for child in view.subviews {
                if let input = editor(in: child) { return input }
            }
            return nil
        }
        let submit = try XCTUnwrap(editor(in: host.view)?.onCommandSubmit)
        func capture(_ name: String) {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let preview = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let evidence = XCTAttachment(image: preview)
            evidence.name = name
            evidence.lifetime = .keepAlways
            add(evidence)
        }
        // 让草稿恢复动画完成。用可控提供方固定慢图状态，截图不能依赖编码器速度。
        try await Task.sleep(for: .milliseconds(450))
        capture("composer-photo-preparation")
        XCTAssertFalse(submit())
        XCTAssertTrue(store.selectedQueuedTurns.isEmpty)
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertEqual(store.photoPreparations.status(for: scope)?.showWaitHint, true)
        XCTAssertEqual(PhoneComposerPresentation.trailingAction(
            canSubmitDraft: false, isStopPrimaryAction: false, preparingImages: true
        ), .send)
        XCTAssertEqual(PhoneComposerPresentation.trailingAction(
            canSubmitDraft: false, isStopPrimaryAction: true, preparingImages: true
        ), .stop)
        provider.yield(data)
        await job.value
        host.view.layoutIfNeeded()
        XCTAssertFalse(store.photoPreparations.isPreparing(scope))
        XCTAssertNotNil(store.photoPreparations.status(for: scope)?.error)
        XCTAssertEqual(store.composerDraft(for: scope).text, "保留这段文字")
        XCTAssertEqual(store.composerDraft(for: scope).attachments.count, 1)
        try await Task.sleep(for: .milliseconds(450))
        capture("composer-photo-partial")
        XCTAssertTrue(try XCTUnwrap(editor(in: host.view)?.onCommandSubmit)())
        for _ in 0..<80 where store.selectedQueuedTurns.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.selectedQueuedTurns.map(\.imageCount), [1])
        XCTAssertEqual(store.selectedQueuedTurns.first?.payload.textPrompt, "保留这段文字")
        XCTAssertTrue(store.composerDraft(for: scope).isEmpty)
        store.interruptSelectedTurn()
        store.interruptSelectedTurn()
        XCTAssertTrue(store.isStoppingSelectedTurn)
        XCTAssertEqual(socket.sentCtrlCCount, 1)
        try await Task.sleep(for: .milliseconds(250))
        capture("composer-stopping")
    }
}
