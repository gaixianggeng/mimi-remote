import AVFoundation
import SwiftUI
import UIKit

enum QRCodeScannerRecoveryAction: Equatable {
    case openSettings
    case retryScanning
    /// 电脑配对窗口里的「复制配对链接」与二维码是同一条链接。Mac App 不显示地址和访问码，
    /// 扫不了码的 DMG 用户只能走这一条，所以它排在手动输入地址前面（#554）。
    case pasteLink
    case manualConnection
    /// 电脑已改用托管连接、这台设备还没开通时，直接去开通页。
    case openManagedConnection
    /// 仅限 `PairingOnboardingFixURL` 白名单内的固定 HTTPS 说明链接，绝不接受任意 URL 或私有 scheme。
    case openHelpURL(PairingOnboardingFixURL)
}
enum QRCodeScannerFailure: Equatable {
    case permissionDenied
    case permissionRestricted
    case cameraUnavailable
    case configurationFailed(String)
    case rejectedCode(String)
    case managedConnectionRequired(String)
    case onboardingError(MappedPairingError)

    static func cameraInputCreationFailed(_: Error) -> QRCodeScannerFailure {
        // 相机框架的错误只适合诊断，扫码页应给出用户能执行的替代方式。
        .configurationFailed(L10n.text("ui.unable_to_access_camera_input_please_use_manual"))
    }

    var message: String {
        switch self {
        case .permissionDenied:
            return L10n.text("ui.mimi_doesn_t_have_camera_permissions_and_can")
        case .permissionRestricted:
            return L10n.text("ui.the_current_device_restricts_camera_access_and_cannot")
        case .cameraUnavailable:
            return L10n.text("ui.the_current_device_does_not_have_a_camera")
        case .configurationFailed(let reason):
            return reason
        case .rejectedCode(let reason):
            return reason
        case .managedConnectionRequired(let reason):
            return reason
        case .onboardingError(let mapped):
            return mapped.userFacingMessage
        }
    }

    var recoveryActions: [QRCodeScannerRecoveryAction] {
        switch self {
        case .permissionDenied, .permissionRestricted:
            return [.openSettings, .pasteLink, .manualConnection]
        case .cameraUnavailable, .configurationFailed:
            return [.pasteLink, .manualConnection]
        case .rejectedCode:
            return [.retryScanning, .pasteLink, .manualConnection]
        case .managedConnectionRequired:
            // 换入口或手动输入都绕不过准入，只给开通和重新扫码。
            return [.openManagedConnection, .retryScanning]
        case .onboardingError(let mapped):
            switch mapped.action {
            case .openManagedConnection:
                return [.openManagedConnection, .retryScanning]
            case .openURL(let fixURL):
                return [.openHelpURL(fixURL), .retryScanning, .pasteLink]
            case .retry, .showDateTimeGuidanceAndRetry, .desktopGuidanceAndRescan, .none:
                return [.retryScanning, .pasteLink, .manualConnection]
            }
        }
    }
}

enum QRCodeScannerSubmissionResult: Equatable {
    case accepted(String)
    /// 扫到的是邀请码并已开通：不论从哪个入口扫，标题都说「开通成功」而不是「连接成功」（#989）。
    case activated(String)
    case cancelled
    case rejected(String)
    case requiresManagedConnection(String)
    case onboardingFailure(MappedPairingError)
}

enum QRCodeScannerSubmissionPhase: Equatable {
    enum Source: Equatable {
        case camera
        case pastedLink
    }

    case ready
    case verifying
    case awaitingResumption

    mutating func begin(from source: Source) -> Bool {
        guard self == .ready || (self == .awaitingResumption && source == .pastedLink) else { return false }
        self = .verifying
        return true
    }

    mutating func finish(with result: QRCodeScannerSubmissionResult) {
        self = result == .cancelled ? .awaitingResumption : .ready
    }

    mutating func resumeScanning() {
        if self == .awaitingResumption { self = .ready }
    }
}

/// 同一个取景器的两种用途：连电脑，或扫另一台设备出示的邀请码（#989）。
enum QRCodeScannerPurpose: Equatable {
    case pairing
    case redemption

    var title: String {
        L10n.text(self == .pairing ? "ui.scan_the_pairing_qr_code" : "ui.managed_transfer_scan_title")
    }

    var guidance: String {
        L10n.text(self == .pairing ? "ui.scan_guidance_aim" : "ui.managed_transfer_scan_guidance")
    }

    var submittingMessage: String {
        L10n.text(self == .pairing ? "ui.verifying_mac_connection" : "ui.managed_transfer_activating")
    }

    var successTitle: String {
        L10n.text(self == .pairing ? "ui.connection_successful" : "ui.managed_transfer_success_title")
    }

    /// 粘贴配对链接和手动输入地址都是连电脑的后备，开通时出现只会把人带偏。
    func allows(_ action: QRCodeScannerRecoveryAction) -> Bool {
        if case .openHelpURL = action {
            return self == .pairing
        }
        return self == .pairing || (action != .pasteLink && action != .manualConnection)
    }
}

struct QRCodeScannerSheet: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var scannerFailure: QRCodeScannerFailure?
    @State private var isCameraReady = false
    @State private var submissionPhase = QRCodeScannerSubmissionPhase.ready
    @State private var completionMessage: String?
    @State private var completionTitle: String?
    @State private var submissionTask: Task<Void, Never>?
    /// 相机对着屏幕一直没识别到时才出现的求助卡片；过去扫码页永不超时，也没有下一步（#554）。
    @State private var showsScanHelp = false
    /// 粘贴的配对链接不经过相机：验证期间不渲染取景器，免得没有相机的设备又把失败页翻回来。
    @State private var isUsingPastedLink = false

    /// 相机就绪后这么久还没识别到二维码，就给出「扫不到怎么办」。
    static let scanHelpDelay: Duration = .seconds(20)

    let onDismiss: () -> Void
    let onChooseManualConnection: () -> Void
    /// 宿主页能打开托管连接开通页时才传入；没有时失败页不显示这个按钮。
    var onOpenManagedConnection: (() -> Void)? = nil
    var purpose: QRCodeScannerPurpose = .pairing
    let onCode: (String) async -> QRCodeScannerSubmissionResult

    var body: some View {
        NavigationStack {
            ZStack {
                if submissionPhase == .awaitingResumption {
                    scannerCancellationContent
                } else if let scannerFailure {
                    scannerFailureContent(scannerFailure)
                        .transition(.opacity)
                } else if isUsingPastedLink {
                    pastedLinkStatusContent
                } else {
                    scannerContent
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(purpose.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.text("ui.close")) {
                        // 明确只改父页面持有的扫码展示状态，不能用嵌套环境 dismiss 误关设置页。
                        dismissScanner()
                    }
                    .accessibilityIdentifier("qrScanner.close")
                }
            }
        }
        .onDisappear {
            submissionTask?.cancel()
            submissionTask = nil
        }
    }

    private var isScanningEnabled: Bool {
        isCameraReady && submissionPhase == .ready && completionMessage == nil && scannerFailure == nil
    }

    private var scannerContent: some View {
        ZStack {
            QRCodeScannerView(isScanningEnabled: isScanningEnabled) { value in
                guard isScanningEnabled else { return }
                submit(value, from: .camera)
            } onError: { failure in
                scannerFailure = failure
            } onReady: {
                isCameraReady = true
            }

            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(.white.opacity(0.9), lineWidth: 3)
                .frame(width: 240, height: 240)
                .allowsHitTesting(false)

            if !isCameraReady {
                scannerStatusCard(
                    title: L10n.text("ui.starting_camera"),
                    message: L10n.text("ui.if_a_permission_request_pops_up_allow_camera"),
                    showsProgress: true
                )
            } else if let completionMessage {
                scannerStatusCard(
                    title: completionTitle ?? purpose.successTitle,
                    message: completionMessage,
                    systemImage: "checkmark.circle.fill"
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .accessibilityIdentifier("qrScanner.connectionSuccess")
            } else if submissionPhase == .verifying {
                scannerStatusCard(
                    title: L10n.text("ui.qr_code_recognized"),
                    message: purpose.submittingMessage,
                    showsProgress: true
                )
            } else if isScanningEnabled {
                scanGuidance
            }
        }
        .task(id: isScanningEnabled) {
            // 求助卡片讲的都是连电脑的出路，开通时不出现。
            guard purpose == .pairing, isScanningEnabled, !showsScanHelp else { return }
            do {
                try await Task.sleep(for: Self.scanHelpDelay)
            } catch {
                return
            }
            guard isScanningEnabled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                showsScanHelp = true
            }
            // 卡片出现在取景器上，旁白用户看不到画面变化，需要主动播报。
            UIAccessibility.post(notification: .announcement, argument: L10n.text("ui.scan_help_title"))
        }
    }

    /// 取景框下方常驻一句「对准哪里」；久扫不到时换成求助卡片，给出两条不依赖相机的出路。
    private var scanGuidance: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)
            if showsScanHelp {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.text("ui.scan_help_title"))
                        .font(.headline)
                    Text(L10n.text("ui.scan_help_not_installed"))
                    Text(L10n.text("ui.scan_help_expired"))
                    HStack(spacing: 10) {
                        recoveryButton(.pasteLink, isPrimary: true)
                        recoveryButton(.manualConnection, isPrimary: false)
                    }
                    .tint(themeStore.alwaysDarkTokens.primaryAction)
                    // 帮助卡压在相机画面的黑底上，按钮与失败页一样按深色取色。
                    .environment(\.colorScheme, .dark)
                    .padding(.top, 4)
                }
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(18)
                .frame(maxWidth: 440, alignment: .leading)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .transition(.opacity)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("qrScanner.help")
            } else {
                Text(purpose.guidance)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.55), in: Capsule())
                    .accessibilityIdentifier("qrScanner.guidance")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 40)
    }

    private var pastedLinkStatusContent: some View {
        ZStack {
            Color.black
            if let completionMessage {
                scannerStatusCard(
                    title: completionTitle ?? purpose.successTitle,
                    message: completionMessage,
                    systemImage: "checkmark.circle.fill"
                )
                .accessibilityIdentifier("qrScanner.connectionSuccess")
            } else {
                scannerStatusCard(
                    title: L10n.text("ui.pairing_link_received"),
                    message: L10n.text("ui.verifying_mac_connection"),
                    showsProgress: true
                )
            }
        }
    }

    private func scannerStatusCard(
        title: String,
        message: String,
        systemImage: String? = nil,
        showsProgress: Bool = false
    ) -> some View {
        VStack(spacing: 12) {
            if showsProgress {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: 420)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding()
        .accessibilityElement(children: .combine)
    }

    private func scannerFailureContent(_ failure: QRCodeScannerFailure) -> some View {
        scannerRecoveryContent(
            title: L10n.text("ui.unable_to_scan_code"),
            message: failure.message,
            actions: visibleRecoveryActions(failure)
        )
        .accessibilityIdentifier("qrScanner.failure")
    }

    private var scannerCancellationContent: some View {
        scannerRecoveryContent(
            title: L10n.text("ui.pairing_verification_cancelled"),
            message: nil,
            actions: [.retryScanning, .pasteLink].filter(purpose.allows)
        )
        .accessibilityIdentifier("qrScanner.cancelled")
    }

    private func scannerRecoveryContent(
        title: String,
        message: String?,
        actions: [QRCodeScannerRecoveryAction]
    ) -> some View {
        // 恢复页始终铺纯黑底，按钮与文字都按深色取色；浅色主题的深色主操作压在黑底上读不清。
        let tokens = themeStore.alwaysDarkTokens

        return ZStack {
            Color.black

            VStack(spacing: 18) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                    if let message {
                        Text(message)
                            .font(.body)
                            .foregroundStyle(.white.opacity(0.76))
                            .multilineTextAlignment(.center)
                    }
                }

                VStack(spacing: 10) {
                    // 第一个恢复动作是主按钮，其余是次按钮，顺序即推荐顺序。
                    ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                        recoveryButton(action, isPrimary: index == 0)
                    }
                }
                // 显式配对主操作底色与前景：默认深色的主操作是浅灰，只能配黑字。
                .tint(tokens.primaryAction)
                .frame(maxWidth: 320)
            }
            .foregroundStyle(.white)
            .padding(28)
            .frame(maxWidth: 440)
        }
        // 系统按钮样式也按深色绘制，与 tokens 保持一致。
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func recoveryButton(_ action: QRCodeScannerRecoveryAction, isPrimary: Bool) -> some View {
        let button = Button {
            switch action {
            case .openSettings:
                openAppSettings()
            case .retryScanning:
                isCameraReady = false
                isUsingPastedLink = false
                scannerFailure = nil
                submissionPhase.resumeScanning()
            case .pasteLink:
                pastePairingLink()
            case .manualConnection:
                chooseManualConnection()
            case .openManagedConnection:
                onOpenManagedConnection?()
            case .openHelpURL(let fixURL):
                openURL(fixURL.url)
            }
        } label: {
            Text(recoveryTitle(action))
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)

        // 恢复按钮只出现在黑底上（失败页、扫码帮助卡），统一按深色取色。
        let tokens = themeStore.alwaysDarkTokens
        if isPrimary {
            button
                .buttonStyle(.borderedProminent)
                // 扫码页始终使用深色主题，所有预设的主按钮都用黑字才能达到 4.5:1。
                .foregroundStyle(.black)
        } else {
            button
                .buttonStyle(.bordered)
                // 描边按钮的文字是前景，不跟按钮底色走（#416）。
                .tint(tokens.accentText)
        }
    }

    private func recoveryTitle(_ action: QRCodeScannerRecoveryAction) -> String {
        switch action {
        case .openSettings:
            L10n.text("ui.go_to_system_settings")
        case .retryScanning:
            L10n.text("ui.continue_to_scan_the_code")
        case .pasteLink:
            L10n.text("ui.paste_pairing_link")
        case .manualConnection:
            L10n.text("ui.use_manual_connection_instead")
        case .openManagedConnection:
            L10n.text("ui.managed_devices_subscribe_action")
        case .openHelpURL:
            L10n.text("ui.pairing_onboarding_open_guide")
        }
    }

    private func visibleRecoveryActions(_ failure: QRCodeScannerFailure) -> [QRCodeScannerRecoveryAction] {
        failure.recoveryActions.filter {
            purpose.allows($0) && ($0 != .openManagedConnection || onOpenManagedConnection != nil)
        }
    }

    /// 粘贴的链接与扫到的二维码走同一条提交流程：同样的「已识别 / 正在验证」反馈，
    /// 验证通过后同样关闭扫码页。
    private func pastePairingLink() {
        guard submissionPhase != .verifying, completionMessage == nil else { return }
        guard let value = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty else {
            submissionPhase = .ready
            scannerFailure = .rejectedCode(L10n.text("ui.clipboard_does_not_contain_connection_info"))
            return
        }
        showsScanHelp = false
        submit(value, from: .pastedLink)
    }

    private func chooseManualConnection() {
        scannerFailure = nil
        // 父页面只负责展开已经存在的手动连接区域，扫码 Sheet 不复制连接表单和状态。
        onChooseManualConnection()
        dismissScanner()
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            chooseManualConnection()
            return
        }
        scannerFailure = nil
        dismissScanner()
        UIApplication.shared.open(url)
    }

    private func dismissScanner(cancelSubmission: Bool = true) {
        if cancelSubmission {
            submissionTask?.cancel()
        }
        onDismiss()
    }

    private func submit(_ value: String, from source: QRCodeScannerSubmissionPhase.Source) {
        guard completionMessage == nil, submissionPhase.begin(from: source) else {
            return
        }

        // 先停扫并在当前页面给出明确反馈；只有验证通过后才关闭，避免“相机刚弹出就退回”的错觉。
        isUsingPastedLink = source == .pastedLink
        scannerFailure = nil
        submissionTask?.cancel()
        submissionTask = Task { @MainActor in
            let result: QRCodeScannerSubmissionResult
            if let rejection = ManagedRedemptionLink.scannerRejection(for: value) {
                result = rejection
            } else {
                result = await onCode(value)
            }
            guard !Task.isCancelled else {
                return
            }

            submissionPhase.finish(with: result)
            switch result {
            case .accepted(let message), .activated(let message):
                // 二维码可能在相机首帧就被识别；先展示明确完成态，避免直接关闭被误认为相机没有打开。
                if case .activated = result {
                    completionTitle = L10n.text("ui.managed_transfer_success_title")
                }
                completionMessage = message
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else {
                    return
                }
                dismissScanner(cancelSubmission: false)
            case .cancelled:
                break
            case .rejected(let message):
                scannerFailure = .rejectedCode(message)
            case .requiresManagedConnection(let message):
                scannerFailure = .managedConnectionRequired(message)
            case .onboardingFailure(let mapped):
                if mapped.action == .openManagedConnection {
                    scannerFailure = .managedConnectionRequired(mapped.userFacingMessage)
                } else {
                    scannerFailure = .onboardingError(mapped)
                }
            }
            submissionTask = nil
        }
    }
}

private struct QRCodeScannerView: UIViewControllerRepresentable {
    let isScanningEnabled: Bool
    let onCode: (String) -> Void
    let onError: (QRCodeScannerFailure) -> Void
    let onReady: () -> Void

    func makeUIViewController(context: Context) -> QRCodeScannerViewController {
        let viewController = QRCodeScannerViewController(onCode: onCode, onError: onError, onReady: onReady)
        viewController.setScanningEnabled(isScanningEnabled)
        return viewController
    }

    func updateUIViewController(_ uiViewController: QRCodeScannerViewController, context: Context) {
        uiViewController.setScanningEnabled(isScanningEnabled)
    }
}

private final class QRCodeScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "MimiRemote.QRCodeScanner.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didReadCode = false
    private var isScanningEnabled = false
    private var isViewVisible = false

    private let onCode: (String) -> Void
    private let onError: (QRCodeScannerFailure) -> Void
    private let onReady: () -> Void

    init(
        onCode: @escaping (String) -> Void,
        onError: @escaping (QRCodeScannerFailure) -> Void,
        onReady: @escaping () -> Void
    ) {
        self.onCode = onCode
        self.onError = onError
        self.onReady = onReady
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        prepareCameraAccess()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isViewVisible = true
        if isScanningEnabled, previewLayer != nil {
            startScanning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isViewVisible = false
        stopScanning()
    }

    deinit {
        stopScanning()
    }

    func setScanningEnabled(_ enabled: Bool) {
        guard isScanningEnabled != enabled else {
            return
        }
        isScanningEnabled = enabled
        if enabled {
            didReadCode = false
            if isViewVisible, previewLayer != nil {
                startScanning()
            }
        } else {
            stopScanning()
        }
    }

    private func prepareCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.reportFailure(.permissionDenied)
                    }
                }
            }
        case .denied:
            reportFailure(.permissionDenied)
        case .restricted:
            reportFailure(.permissionRestricted)
        @unknown default:
            reportFailure(.cameraUnavailable)
        }
    }

    private func configureSession() {
        guard previewLayer == nil else {
            startScanning()
            return
        }
        guard let device = AVCaptureDevice.default(for: .video) else {
            reportFailure(.cameraUnavailable)
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard captureSession.canAddInput(input) else {
                reportFailure(.configurationFailed(L10n.text("ui.unable_to_access_camera_input_please_use_manual")))
                return
            }
            captureSession.addInput(input)
        } catch {
            reportFailure(.cameraInputCreationFailed(error))
            return
        }

        let output = AVCaptureMetadataOutput()
        guard captureSession.canAddOutput(output) else {
            reportFailure(.configurationFailed(L10n.text("ui.the_current_camera_does_not_support_qr_code")))
            return
        }
        captureSession.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.insertSublayer(layer, at: 0)
        previewLayer = layer
        reportReady()

        if isScanningEnabled, isViewVisible {
            startScanning()
        }
    }

    private func reportFailure(_ failure: QRCodeScannerFailure) {
        // Representable 创建和系统权限回调期间不能同步改写 SwiftUI State，统一延后到下一次主队列。
        DispatchQueue.main.async { [weak self] in
            self?.onError(failure)
        }
    }

    private func reportReady() {
        // 相机配置也可能发生在 makeUIViewController 链路内，同样异步交回 SwiftUI。
        DispatchQueue.main.async { [weak self] in
            self?.onReady()
        }
    }

    private func startScanning() {
        // AVCaptureSession 启停放到后台队列，避免设置页打开扫码时阻塞 SwiftUI 主线程。
        sessionQueue.async { [captureSession] in
            if !captureSession.isRunning {
                captureSession.startRunning()
            }
        }
    }

    private func stopScanning() {
        sessionQueue.async { [captureSession] in
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didReadCode,
              let object = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
                .first(where: { $0.type == .qr }),
              let value = object.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else {
            return
        }

        // 第一次读到二维码后立刻停扫，防止同一个码连续触发多次连接测试。
        didReadCode = true
        stopScanning()
        onCode(value)
    }
}
