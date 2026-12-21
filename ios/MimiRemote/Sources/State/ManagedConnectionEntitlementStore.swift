import Foundation

struct ManagedConnectionPurchaseEvidence: Equatable, Sendable {
    let transactionID: UInt64
    let productID: String
    let signedAppTransaction: String
    let signedTransaction: String
}

/// 兑换码的文本解析：用户可能粘贴整段消息，也可能点链接打开 App（#949）。
enum ManagedRedemptionCode {
    /// 从任意文本里取出第一个兑换码，统一成 MIMI-XXXX-XXXX-XXXX-XXXX。
    static func extract(from text: String) -> String? {
        let pattern = "MIMI[-\\s]*((?:[0-9A-Z][-\\s]*){16})"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        let body = text[range].uppercased().filter { $0.isLetter || $0.isNumber }
        var groups: [String] = []
        var rest = Substring(body)
        while !rest.isEmpty {
            groups.append(String(rest.prefix(4)))
            rest = rest.dropFirst(4)
        }
        return "MIMI-" + groups.joined(separator: "-")
    }
}

/// 识别旧内测链接，避免把它交给电脑配对流程。
struct ManagedRedemptionLink: Equatable {
    let code: String?

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "mimi" || scheme == "mimiremote",
              url.host?.lowercased() == "redeem"
        else {
            return nil
        }
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "code" }?.value
        code = value.flatMap(ManagedRedemptionCode.extract(from:))
    }

    static var retiredMessage: String { L10n.text("ui.relay_redemption_ended") }

    static func scannerRejection(for rawValue: String) -> QRCodeScannerSubmissionResult? {
        guard let url = URL(string: rawValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              Self(url: url) != nil else { return nil }
        return .rejected(retiredMessage)
    }

    /// 已开通的设备出示给另一台设备的二维码内容（#989）。
    static func url(forCode code: String) -> URL? {
        var components = URLComponents()
        components.scheme = "mimi"
        components.host = "redeem"
        components.queryItems = [URLQueryItem(name: "code", value: code)]
        return components.url
    }
}

@MainActor
final class ManagedConnectionEntitlementStore: ObservableObject {
    enum RestoreResult: Equatable {
        case restored
        case redemptionOnly
        case noActiveSubscription
    }

    /// 只描述这一次用户操作。已有内测资格不等于刚买到了 Apple 订阅。
    enum PurchaseResult: Equatable {
        case purchased
        case pending
        case sync
        case cancelled
        case offerChanged
        case failed(String)
        case superseded
    }

    enum PurchaseWait: Equatable {
        case pending
        case sync
    }

    /// 购买进度和已有的使用资格相互独立。原有内测资格仍可用时，也可能正在等待 Apple 批准。
    /// 交易凭据只保存在内存，重启后由 StoreKit 当前权益和未结束交易的监听重新提供。
    private enum WaitingPurchase {
        case pending(productID: String)
        case sync(ManagedConnectionTransactionEvidence)

        func matches(_ evidence: ManagedConnectionTransactionEvidence) -> Bool {
            switch self {
            case .pending(let productID):
                // Apple 批准前还没有交易号。
                productID == evidence.productID
            case .sync(let pending):
                pending.transactionID == evidence.transactionID && pending.productID == evidence.productID
            }
        }
    }

    // 支付弹窗和首次送验期间可能先收到 StoreKit 更新。只记当前操作见过的交易，不保存签名。
    private var updatesDuringPurchase: [UInt64: String]?
    @Published private var waitingPurchase: WaitingPurchase?

    var purchaseWait: PurchaseWait? {
        switch waitingPurchase {
        case .pending: .pending
        case .sync: .sync
        case nil: nil
        }
    }

    var waitingProductID: String? {
        switch waitingPurchase {
        case .pending(let productID): productID
        case .sync(let evidence): evidence.productID
        case nil: nil
        }
    }

    enum Status: Equatable {
        case loading
        case available
        case resolving
        case entitled(ManagedConnectionEntitlement)
        case pending
        case expired
        case revoked
        case failed(String)
    }

    @Published private(set) var products: [ManagedConnectionProduct] = []
    /// 和商品同一次加载读到的商店地区，用来解释商品为什么是空的（#1006）。
    @Published private(set) var storefrontCountryCode: String?
    @Published private(set) var status: Status = .loading {
        didSet { stateRevision &+= 1 }
    }
    @Published private(set) var currentGrant: ManagedConnectionEntitlementGrant?
    /// 即使旧授权仍可用，也要能说明这次恢复未能完成。用户取消和查无购买不算错误。
    @Published private(set) var restoreErrorMessage: String?
    @Published private(set) var redemptionErrorMessage: String?
    private(set) var currentEvidence: ManagedConnectionTransactionEvidence?

    private let storeKit: any ManagedConnectionStoreKitClient
    private let entitlementAPI: any ManagedConnectionEntitlementAPIClient
    private let redemptionCodes: any ManagedConnectionRedemptionCodeStoring
    // Keychain 写入失败时兜底：服务端已接受这个码，本次运行仍要能续签和管理设备。
    private var unsavedRedemptionCode: String?
    private let now: () -> Date
    private let sleepUntil: @Sendable (Date) async throws -> Void
    private var operationGeneration = 0
    private var productGeneration = 0
    // 操作开始序号不能识别同一操作稍后提交的结果；页面回滚还须检查状态版本。
    private var stateRevision = 0
    private var authoritativeGeneration: Int?
    private var restoringGeneration: Int?
    private var needsEntitlementRefresh = false
    // 购买等待期间仍须处理撤销事件，因此用计数覆盖这两个操作的重叠区间。
    @Published private var activeTransactionOperations = 0

    init(
        storeKit: any ManagedConnectionStoreKitClient,
        entitlementAPI: any ManagedConnectionEntitlementAPIClient,
        redemptionCodes: any ManagedConnectionRedemptionCodeStoring = InMemoryManagedConnectionRedemptionCodeStore(),
        now: @escaping () -> Date = Date.init,
        sleepUntil: @escaping @Sendable (Date) async throws -> Void = { date in
            let delay = max(0, date.timeIntervalSinceNow)
            if delay > 0 {
                try await Task.sleep(for: .seconds(delay))
            }
        }
    ) {
        self.storeKit = storeKit
        self.entitlementAPI = entitlementAPI
        self.redemptionCodes = redemptionCodes
        self.now = now
        self.sleepUntil = sleepUntil
    }

    func load() async {
        let generation = operationGeneration
        let previousGrant = usableCurrentGrant
        let previousStatus = status
        if activeTransactionOperations == 0 { status = .loading }
        let revision = stateRevision
        do {
            try await reloadProducts()
            guard isLatest(generation), stateRevision == revision,
                  activeTransactionOperations == 0 else { return }
            await refreshEntitlement()
        } catch is CancellationError {
            guard isLatest(generation), stateRevision == revision,
                  activeTransactionOperations == 0 else { return }
            restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
        } catch {
            guard isLatest(generation), stateRevision == revision,
                  activeTransactionOperations == 0 else { return }
            restore(previousGrant, otherwise: .failed(userFacingMessage(for: error)))
        }
    }

    /// 冷启动时交易监听可能比商品列表先到。等待页只补商品信息，不重新送验或发起恢复。
    func loadWaitingProductsIfNeeded() async {
        guard waitingProductID != nil, products.isEmpty else { return }
        try? await reloadProducts()
    }

    func refreshProducts() async {
        guard productGeneration > 0 else { return }
        // 商品刷新失败保留已显示的价格；它不能清除已确认的订阅权益。
        try? await reloadProducts()
    }

    func observeStorefrontUpdates() async {
        for await _ in storeKit.storefrontUpdates() {
            guard !Task.isCancelled else { return }
            await refreshProducts()
        }
    }

    private func reloadProducts() async throws {
        productGeneration &+= 1
        let generation = productGeneration
        do {
            let loadedProducts = try await storeKit.products()
            let loadedCountryCode = await storeKit.storefrontCountryCode()
            try Task.checkCancellation()
            guard generation == productGeneration else { return }
            products = loadedProducts
            storefrontCountryCode = loadedCountryCode
        } catch {
            guard generation == productGeneration else { return }
            throw error
        }
    }

    enum ProductsUnavailableReason: Equatable {
        /// 商店或网络暂时拿不到商品，稍后会恢复。
        case temporarilyUnavailable
        /// 当前 App Store 地区不销售 Mimi 中转（#1006）。
        case notSoldInStorefront
    }

    /// 商品为空时的原因；有商品时为 nil。只有确认地区不在销售范围才算地区限制。
    var productsUnavailableReason: ProductsUnavailableReason? {
        guard products.isEmpty else { return nil }
        if ManagedConnectionSalesRegion.isSold(inStorefront: storefrontCountryCode) == false {
            return .notSoldInStorefront
        }
        return .temporarilyUnavailable
    }

    func refreshEntitlement() async {
        // 系统支付/恢复弹窗也会触发前台刷新；普通读取不能抢占交易处理。
        guard activeTransactionOperations == 0 else {
            needsEntitlementRefresh = true
            return
        }
        let generation = beginOperation()
        await refreshEntitlement(generation: generation)
    }

    func observeTransactionUpdates() async {
        // Ask to Buy、另一设备购买等交易会在 App 运行期间异步完成。
        // 收到变化后仍走统一的服务端校验路径，监听器本身不直接授予权益。
        // 单个商品任务合并重复通知，慢商品请求不会挡住撤销事件；监听结束时一起取消。
        let refreshes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let productRefresh = Task {
            for await _ in refreshes.stream {
                guard !Task.isCancelled else { return }
                await refreshProducts()
            }
        }
        defer {
            refreshes.continuation.finish()
            productRefresh.cancel()
        }
        for await update in storeKit.transactionUpdates() {
            guard !Task.isCancelled else { return }
            switch update {
            case .verified(let evidence):
                await resolveTransactionUpdate(evidence)
                await refreshDeferredEntitlement()
                refreshes.continuation.yield(())
            case .unverified:
                // 未验证事件本身不能改变权益；重新读取 Apple 当前已验证权益。
                await refreshEntitlement()
            }
        }
    }

    func maintainCurrentGrant() async {
        guard let scheduledGrant = usableCurrentGrant else { return }
        var refreshAt = scheduledGrant.tokenExpiresAt.addingTimeInterval(-60)

        while !Task.isCancelled {
            do {
                try await sleepUntil(max(refreshAt, now()))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  currentGrant?.token == scheduledGrant.token,
                  currentGrant?.tokenExpiresAt == scheduledGrant.tokenExpiresAt
            else {
                return
            }

            await refreshEntitlement()

            guard currentGrant?.token == scheduledGrant.token,
                  currentGrant?.tokenExpiresAt == scheduledGrant.tokenExpiresAt,
                  now() < scheduledGrant.tokenExpiresAt
            else {
                return
            }
            // 提前刷新遇到瞬时故障时，最迟在旧 Token 到期时再尝试一次。
            refreshAt = scheduledGrant.tokenExpiresAt
        }
    }

    private func resolveTransactionUpdate(_ evidence: ManagedConnectionTransactionEvidence) async {
        updatesDuringPurchase?[evidence.transactionID] = evidence.productID
        restoreErrorMessage = nil
        activeTransactionOperations += 1
        defer { activeTransactionOperations -= 1 }
        let generation = beginOperation()
        let previousStatus = status
        status = .resolving
        await resolveVerifiedTransaction(
            evidence, generation: generation, previousGrant: usableCurrentGrant, previousStatus: previousStatus
        )
    }

    /// 新购、交易监听和当前权益统一交给服务端裁决。Apple 已确认但尚未获得授权时不能再次扣款。
    @discardableResult
    private func resolveVerifiedTransaction(
        _ evidence: ManagedConnectionTransactionEvidence,
        generation: Int,
        previousGrant: ManagedConnectionEntitlementGrant?,
        previousStatus: Status,
        fromCurrentEntitlement: Bool = false
    ) async -> PurchaseResult {
        let matchesWait = waitingPurchase?.matches(evidence) == true
        let isRetry = purchaseWait == .sync && matchesWait
        let shouldFinishOnRejection = !fromCurrentEntitlement || isRetry
        do {
            let grant = try await resolve(evidence)
            guard isLatest(generation) else { return .superseded }
            currentGrant = grant
            currentEvidence = evidence
            authoritativeGeneration = generation
            if matchesWait { waitingPurchase = nil }
            status = .entitled(grant.entitlement)
            await storeKit.finish(transactionID: evidence.transactionID)
            return .purchased
        } catch {
            guard isLatest(generation) else { return .superseded }
            let terminal = isTerminalServerDecision(error)
            let unverified = (error as? ManagedConnectionEntitlementAPIError) == .rejected(code: "unverified_transaction")
            if terminal || unverified {
                if matchesWait { waitingPurchase = nil }
            } else if waitingPurchase == nil || matchesWait,
                      currentEvidence?.transactionID != evidence.transactionID ||
                      currentEvidence?.productID != evidence.productID {
                // 已经签发过的交易续签失败不算新购。短期授权过期仍由 applyFailure 收回。
                waitingPurchase = .sync(evidence)
            }
            if error is CancellationError {
                restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
                return purchaseWait == .sync ? .sync : .cancelled
            }
            if await fallBackToRedemption(
                after: error,
                evidence: shouldFinishOnRejection ? evidence : nil,
                generation: generation,
                previousGrant: previousGrant,
                previousStatus: previousStatus
            ) {
                return .failed(userFacingMessage(for: error))
            }
            applyFailure(error, fallbackGrant: previousGrant)
            if terminal && shouldFinishOnRejection {
                await storeKit.finish(transactionID: evidence.transactionID)
            }
            return purchaseWait == .sync ? .sync : .failed(userFacingMessage(for: error))
        }
    }

    /// Apple 没有返回当前交易不能证明申请已被拒。只有用户明确确认未获批准，才允许重新选方案。
    /// 已购待同步的回执不能通过此入口丢弃；迟到的批准仍由交易监听处理。
    func leavePendingPurchase() {
        guard purchaseWait == .pending, !isBusy else { return }
        waitingPurchase = nil
        restoreErrorMessage = nil
        if status == .pending { status = .available }
    }

    /// 用户主动检查批准结果或重新同步。不会调用购买，也不会弹出恢复购买的 Apple 鉴权。
    func retryPurchase() async {
        guard waitingPurchase != nil, activeTransactionOperations == 0 else { return }
        restoreErrorMessage = nil
        activeTransactionOperations += 1
        await refreshEntitlement(generation: beginOperation(), checkingPurchase: true)
        activeTransactionOperations -= 1
        await refreshDeferredEntitlement()
        await refreshProducts()
    }

    private func refreshEntitlement(generation: Int, checkingPurchase: Bool = false) async {
        let previousGrant = usableCurrentGrant
        let previousStatus = status
        status = .resolving

        for productID in ManagedConnectionProductID.all.reversed() {
            // 等待同步的交易已经由 Apple 验证过，其他套餐的未验证结果不能阻断重试。
            if case .sync(let pending) = waitingPurchase, pending.productID != productID { continue }
            let outcome = await storeKit.currentEntitlement(productID: productID)
            guard isLatest(generation) else { return }
            switch outcome {
            case .none:
                continue
            case .unverified:
                currentGrant = nil
                currentEvidence = nil
                authoritativeGeneration = generation
                let message = L10n.text("ui.managed_subscription_unverified")
                if restoringGeneration == generation { restoreErrorMessage = message }
                status = .failed(message)
                return
            case .verified(let evidence):
                // 刚换方案时 StoreKit 可能暂时只返回旧订阅，不能用它覆盖正在同步的新交易。
                if case .sync = waitingPurchase, waitingPurchase?.matches(evidence) == false {
                    continue
                }
                await resolveVerifiedTransaction(
                    evidence, generation: generation, previousGrant: previousGrant,
                    previousStatus: previousStatus, fromCurrentEntitlement: true
                )
                return
            }
        }

        if case .sync(let evidence) = waitingPurchase {
            // 已经有 Apple 验证过的购买回执，列表暂时为空时保留等待状态，主动重试仍可送验。
            if checkingPurchase {
                await resolveVerifiedTransaction(
                    evidence, generation: generation, previousGrant: previousGrant, previousStatus: previousStatus
                )
            } else {
                restore(previousGrant, otherwise: .failed(L10n.text("ui.managed_subscription_network_error")))
            }
            return
        }

        // 真实订阅优先；没有订阅时才用保存的内测兑换码续签（#949）。
        if let code = savedRedemptionCode {
            await refreshRedemption(code: code, generation: generation, previousGrant: previousGrant, previousStatus: previousStatus)
            return
        }

        let lapse = purchaseWait == nil ? await storeKit.latestLapse() : nil
        guard isLatest(generation) else { return }
        currentGrant = nil
        currentEvidence = nil
        authoritativeGeneration = generation
        if purchaseWait == .pending {
            status = .pending
            return
        }
        switch lapse {
        case .expired: status = .expired
        case .revoked: status = .revoked
        case nil: status = .available
        }
    }

    /// Apple 交易被判定失效只说明这笔交易不可用，不代表兑换码失效：结束交易后重新核对保存的码。
    /// 没有保存的码或不是明确的失效决定时返回 false，由调用方走原有失败处理。
    private func fallBackToRedemption(
        after error: Error,
        evidence: ManagedConnectionTransactionEvidence?,
        generation: Int,
        previousGrant: ManagedConnectionEntitlementGrant?,
        previousStatus: Status
    ) async -> Bool {
        guard isTerminalServerDecision(error), let code = savedRedemptionCode else { return false }
        // 服务端已撤销的 Apple 授权不能在重新核对内测资格遇到断网或取消时被回滚恢复。
        let keepRedemption = previousGrant?.entitlement.productID == ManagedConnectionProductID.betaRedemption
        if !keepRedemption {
            currentGrant = nil
            currentEvidence = nil
        }
        if let evidence {
            await storeKit.finish(transactionID: evidence.transactionID)
        }
        guard isLatest(generation) else { return true }
        await refreshRedemption(
            code: code,
            generation: generation,
            previousGrant: keepRedemption ? previousGrant : nil,
            previousStatus: keepRedemption ? previousStatus : status(for: error)
        )
        return true
    }

    private func refreshRedemption(
        code: String,
        generation: Int,
        previousGrant: ManagedConnectionEntitlementGrant?,
        previousStatus: Status
    ) async {
        do {
            let grant = try await redeemedGrant(code: code)
            guard isLatest(generation) else { return }
            acceptRedemption(grant, generation: generation)
        } catch is CancellationError {
            guard isLatest(generation) else { return }
            restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
        } catch {
            guard isLatest(generation) else { return }
            if Self.isInvalidRedemptionCode(error) {
                // 服务端已不认这个码，继续保存只会让每次刷新都失败。
                redemptionCodes.delete()
                unsavedRedemptionCode = nil
                currentGrant = nil
                currentEvidence = nil
                authoritativeGeneration = generation
                status = .available
            } else {
                applyRefreshFailure(error)
            }
        }
    }

    /// 输入兑换码开通内测权益。失败只显示错误，不改变已有状态；过期或撤销的提示也不会覆盖原有订阅。
    func redeem(code: String) async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard activeTransactionOperations == 0, !trimmed.isEmpty else { return }
        await performRedemption(code: trimmed)
        await refreshDeferredEntitlement()
    }

    private func performRedemption(code: String) async {
        activeTransactionOperations += 1
        defer { activeTransactionOperations -= 1 }
        let generation = beginOperation()
        let previousGrant = usableCurrentGrant
        let previousStatus = status
        redemptionErrorMessage = nil
        status = .resolving
        do {
            let grant = try await redeemedGrant(code: code)
            guard isLatest(generation) else { return }
            do {
                try redemptionCodes.save(code)
                unsavedRedemptionCode = nil
            } catch {
                // 保存失败只影响下次启动是否要重新输入，不能把服务端已接受的兑换判为失败。
                unsavedRedemptionCode = code
            }
            acceptRedemption(grant, generation: generation)
        } catch is CancellationError {
            guard isLatest(generation) else { return }
            restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
        } catch {
            guard isLatest(generation) else { return }
            redemptionErrorMessage = redemptionMessage(for: error)
            restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
        }
    }

    private func redeemedGrant(code: String) async throws -> ManagedConnectionEntitlementGrant {
        let grant = try await entitlementAPI.redeem(code: code)
        guard grant.entitlement.productID == ManagedConnectionProductID.betaRedemption,
              grant.entitlement.expiresAt > now(),
              grant.tokenExpiresAt > now()
        else {
            throw ManagedConnectionEntitlementAPIError.invalidResponse
        }
        return grant
    }

    private func acceptRedemption(_ grant: ManagedConnectionEntitlementGrant, generation: Int) {
        currentGrant = grant
        currentEvidence = nil
        redemptionErrorMessage = nil
        authoritativeGeneration = generation
        status = .entitled(grant.entitlement)
    }

    private static func isInvalidRedemptionCode(_ error: Error) -> Bool {
        guard let apiError = error as? ManagedConnectionEntitlementAPIError,
              case .rejected(let code) = apiError
        else {
            return false
        }
        return code == "invalid_redemption_code"
    }

    private func redemptionMessage(for error: Error) -> String {
        if let apiError = error as? ManagedConnectionEntitlementAPIError,
           case .rejected(let code) = apiError
        {
            switch code {
            case "expired":
                return L10n.text("ui.managed_redemption_expired")
            case "revoked":
                return L10n.text("ui.managed_redemption_revoked")
            default:
                break
            }
        }
        return userFacingMessage(for: error)
    }

    /// 当前权益来自兑换码时返回这个码，设备管理用它换取管理凭证。
    var managementRedemptionCode: String? {
        guard usableCurrentGrant?.entitlement.productID == ManagedConnectionProductID.betaRedemption else {
            return nil
        }
        return savedRedemptionCode
    }

    private var savedRedemptionCode: String? {
        unsavedRedemptionCode ?? redemptionCodes.load()
    }

    /// 这份权益来自兑换码，可以转给用户的另一台设备（#989）。只看权益本身：
    /// 15 分钟的 token 到期不代表资格失效，刷新时 status 也会短暂变化，入口不能因此消失或闪动。
    var hasTransferableRedemption: Bool {
        guard let entitlement = currentGrant?.entitlement else { return false }
        return entitlement.productID == ManagedConnectionProductID.betaRedemption
            && entitlement.expiresAt > now()
    }

    /// 只在用户确认要出示时读取，不放进视图刷新路径，避免反复访问 Keychain。
    var transferableRedemptionCode: String? {
        hasTransferableRedemption ? savedRedemptionCode : nil
    }

    /// 内测资格与 Apple 订阅单独展示，只有真实订阅可以管理续费。
    var isRedemptionEntitlement: Bool {
        guard case .entitled(let entitlement) = status else { return false }
        return entitlement.productID == ManagedConnectionProductID.betaRedemption
    }

    /// 账号当前已开通 Mimi 中转（含有效订阅与内测兑换码，刷新瞬间凭未过期 grant 保持稳定）。
    var hasActiveEntitlement: Bool {
        ManagedConnectionDevicesView.hasEntitlementForUpgrade(
            status: status,
            grant: currentGrant,
            now: now()
        )
    }

    /// 旧内测设备可以继续使用和管理。新设备配对和自动启用只认正式订阅。
    var canPairNewDevice: Bool {
        guard let entitlement = currentGrant?.entitlement else { return false }
        return entitlement.expiresAt > now() && ManagedConnectionProductID.all.contains(entitlement.productID)
    }

    @discardableResult
    func purchase(productID: String, expected offer: ManagedConnectionProduct? = nil) async -> PurchaseResult {
        guard activeTransactionOperations == 0, waitingPurchase == nil,
              usableCurrentGrant?.entitlement.productID != productID,
              ManagedConnectionProductID.all.contains(productID) else { return .superseded }
        // 点击确认与异步任务启动之间可能已换区或刷新了试用资格。只允许送出确认时的报价。
        guard products.first(where: { $0.id == productID }) == offer else { return .offerChanged }
        restoreErrorMessage = nil
        let generation = beginOperation()
        let result = await performPurchase(productID: productID, expected: offer, generation: generation)
        await refreshDeferredEntitlement()
        await refreshProducts()
        // 前台刷新也会递增代次。若仍在看同一类报价，提醒用户重新确认，绝不自动重购。
        if result == .offerChanged, purchaseWait == nil, status == .available || isRedemptionEntitlement {
            return .offerChanged
        }
        // 用户关闭 Apple 弹窗期间可能已有新交易或撤销生效，不能再显示过时的购买结果。
        guard isLatest(generation) else { return .superseded }
        return result
    }

    private func performPurchase(
        productID: String, expected offer: ManagedConnectionProduct?, generation: Int
    ) async -> PurchaseResult {
        activeTransactionOperations += 1
        updatesDuringPurchase = [:]
        defer {
            updatesDuringPurchase = nil
            activeTransactionOperations -= 1
        }
        let previousGrant = usableCurrentGrant
        let previousStatus = status
        status = .resolving
        do {
            let outcome = try await storeKit.purchase(productID: productID, expected: offer)
            switch outcome {
            case .success(let evidence):
                if isLatest(generation) {
                    let result = await resolveVerifiedTransaction(
                        evidence, generation: generation, previousGrant: previousGrant, previousStatus: previousStatus
                    )
                    if result != .superseded { return result }
                }
                // 同笔交易以监听器的最新裁决为准。异笔通知只能抢占操作，不能丢弃已付款的回执。
                // 购买前没有等待项。若异笔通知也遇到断网，重试应优先送验用户刚确认的交易。
                if updatesDuringPurchase?[evidence.transactionID] != evidence.productID {
                    waitingPurchase = .sync(evidence)
                }
                return .superseded
            case _ where !isLatest(generation):
                return .superseded
            case .cancelled:
                restore(previousGrant, otherwise: .available)
                return .cancelled
            case .pending:
                waitingPurchase = .pending(productID: productID)
                restore(previousGrant, otherwise: .pending)
                return .pending
            case .unverified:
                let message = L10n.text("ui.managed_subscription_unverified")
                restore(previousGrant, otherwise: .failed(message))
                return .failed(message)
            }
        } catch is CancellationError {
            guard isLatest(generation) else { return .superseded }
            restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
            return .cancelled
        } catch ManagedConnectionStoreKitError.offerChanged {
            guard isLatest(generation) else { return .superseded }
            // 作废已展示的报价和在途请求。即使这次重新取价失败，也不能再显示已失效的试用或价格。
            productGeneration &+= 1
            products = []
            storefrontCountryCode = nil
            restore(previousGrant, otherwise: .available)
            return .offerChanged
        } catch {
            guard isLatest(generation) else { return .superseded }
            let message = userFacingMessage(for: error)
            restore(previousGrant, otherwise: .failed(message))
            return .failed(message)
        }
    }

    @discardableResult
    func restorePurchases() async -> RestoreResult? {
        guard activeTransactionOperations == 0, purchaseWait == nil else { return nil }
        let result = await performRestore()
        let generation = operationGeneration
        let revision = stateRevision
        await refreshDeferredEntitlement()
        await refreshProducts()
        // 等待商品期间的新交易决定优先，不能再弹出旧的恢复结果。
        guard isLatest(generation), stateRevision == revision, !Task.isCancelled else { return nil }
        return result
    }

    private func performRestore() async -> RestoreResult? {
        activeTransactionOperations += 1
        let generation = beginOperation()
        restoringGeneration = generation
        restoreErrorMessage = nil
        defer {
            restoringGeneration = nil
            activeTransactionOperations -= 1
        }
        let previousGrant = usableCurrentGrant
        let previousStatus = status
        status = .resolving
        do {
            // AppStore.sync 会弹出系统鉴权，只能由用户明确点击“恢复购买”触发。
            try await storeKit.syncPurchases()
            guard isLatest(generation) else { return nil }
            await refreshEntitlement(generation: generation, checkingPurchase: true)
            // 校验取消或失败时不能把保留的旧状态误当成本次恢复成功。
            guard isLatest(generation), authoritativeGeneration == generation,
                  purchaseWait == nil, !Task.isCancelled else { return nil }
            switch status {
            case .entitled:
                return isRedemptionEntitlement ? .redemptionOnly : .restored
            case .available, .expired, .revoked:
                return .noActiveSubscription
            default:
                return nil
            }
        } catch is CancellationError {
            guard isLatest(generation) else { return nil }
            restoreAfterCancellation(previousGrant, previousStatus: previousStatus)
        } catch {
            guard isLatest(generation) else { return nil }
            let message = userFacingMessage(for: error)
            restoreErrorMessage = message
            restore(previousGrant, otherwise: .failed(message))
        }
        return nil
    }

    private func refreshDeferredEntitlement() async {
        guard activeTransactionOperations == 0, needsEntitlementRefresh else { return }
        // 刷新由另一调用者请求，不能继承已取消的购买或恢复任务的取消状态。
        await Task { @MainActor in
            // 排队期间可能有新交易开始或提交结果，必须在实际消费前重新判断。
            guard activeTransactionOperations == 0, needsEntitlementRefresh else { return }
            needsEntitlementRefresh = false
            // 当前操作已提交授权或拒绝时，不用旧的前台通知再次读取并覆盖它。
            guard authoritativeGeneration != operationGeneration else { return }
            await refreshEntitlement()
        }.value
    }

    var isBusy: Bool {
        activeTransactionOperations > 0 || status == .loading || status == .resolving
    }

    func managementPurchaseEvidence() async throws -> ManagedConnectionPurchaseEvidence {
        guard let currentGrant = usableCurrentGrant,
              let currentEvidence,
              currentEvidence.productID == currentGrant.entitlement.productID
        else {
            throw ManagedConnectionDeviceStoreError.subscriptionRequired
        }
        return ManagedConnectionPurchaseEvidence(
            transactionID: currentEvidence.transactionID,
            productID: currentEvidence.productID,
            signedAppTransaction: try await storeKit.signedAppTransaction(),
            signedTransaction: currentEvidence.signedTransaction
        )
    }

    private func beginOperation() -> Int {
        operationGeneration &+= 1
        return operationGeneration
    }

    private func isLatest(_ generation: Int) -> Bool {
        operationGeneration == generation
    }

    private func resolve(
        _ evidence: ManagedConnectionTransactionEvidence
    ) async throws -> ManagedConnectionEntitlementGrant {
        let signedAppTransaction = try await storeKit.signedAppTransaction()
        let grant = try await entitlementAPI.resolve(
            signedAppTransaction: signedAppTransaction,
            signedTransaction: evidence.signedTransaction
        )
        guard grant.entitlement.productID == evidence.productID,
              grant.entitlement.expiresAt > now(),
              grant.tokenExpiresAt > now()
        else {
            throw ManagedConnectionEntitlementAPIError.invalidResponse
        }
        return grant
    }

    private func userFacingMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription,
           !description.isEmpty
        {
            return description
        }
        return L10n.text("ui.managed_subscription_network_error")
    }

    private func status(for error: Error) -> Status {
        guard let apiError = error as? ManagedConnectionEntitlementAPIError,
              case .rejected(let code) = apiError
        else {
            return .failed(userFacingMessage(for: error))
        }
        switch code {
        case "expired":
            return .expired
        case "revoked":
            return .revoked
        case "no_current_entitlement":
            return .available
        default:
            return .failed(userFacingMessage(for: error))
        }
    }

    private func isTerminalServerDecision(_ error: Error) -> Bool {
        guard let apiError = error as? ManagedConnectionEntitlementAPIError,
              case .rejected(let code) = apiError
        else {
            return false
        }
        return ["expired", "revoked", "no_current_entitlement"].contains(code)
    }

    private var usableCurrentGrant: ManagedConnectionEntitlementGrant? {
        guard let currentGrant,
              currentGrant.entitlement.expiresAt > now(),
              currentGrant.tokenExpiresAt > now()
        else {
            return nil
        }
        return currentGrant
    }

    private func restore(_ grant: ManagedConnectionEntitlementGrant?, otherwise status: Status) {
        if let grant, grant.entitlement.expiresAt > now(), grant.tokenExpiresAt > now() {
            currentGrant = grant
            self.status = .entitled(grant.entitlement)
        } else {
            currentGrant = nil
            self.status = status
        }
    }

    private func applyRefreshFailure(_ error: Error) {
        applyFailure(error, fallbackGrant: usableCurrentGrant)
    }

    private func applyFailure(
        _ error: Error,
        fallbackGrant: ManagedConnectionEntitlementGrant?
    ) {
        let failureStatus = status(for: error)
        switch failureStatus {
        case .available, .expired, .revoked:
            currentGrant = nil
            currentEvidence = nil
            authoritativeGeneration = operationGeneration
            status = failureStatus
        case .failed(let message):
            if restoringGeneration == operationGeneration { restoreErrorMessage = message }
            if let apiError = error as? ManagedConnectionEntitlementAPIError,
               case .rejected(let code) = apiError,
               code == "unverified_transaction"
            {
                currentGrant = nil
                currentEvidence = nil
                authoritativeGeneration = operationGeneration
                status = failureStatus
            } else {
                restore(fallbackGrant, otherwise: failureStatus)
            }
        default:
            restore(fallbackGrant, otherwise: failureStatus)
        }
    }

    private func restoreAfterCancellation(
        _ grant: ManagedConnectionEntitlementGrant?,
        previousStatus: Status
    ) {
        if let grant {
            restore(grant, otherwise: .available)
            return
        }
        currentGrant = nil
        switch previousStatus {
        case .available, .pending, .expired, .revoked, .failed:
            status = previousStatus
        case .entitled(let entitlement) where entitlement.expiresAt > now():
            status = .entitled(entitlement)
        case .loading, .resolving, .entitled:
            status = .available
        }
    }
}
