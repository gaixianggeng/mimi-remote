import Foundation
import StoreKit

enum ManagedConnectionProductID {
    static let monthly = "com.gaixianggeng.mimi.managed.monthly"
    static let annual = "com.gaixianggeng.mimi.managed.annual"
    static let all = [monthly, annual]
    /// 内测兑换码的权益标识，不是 App Store 商品，不参与购买和商品加载（#949）。
    static let betaRedemption = "com.gaixianggeng.mimi.managed.beta"
}

/// Mimi 中转只在这些 App Store 地区销售（#1006）。中转服务器在中国大陆，其他地区不建议开通；
/// 实际销售范围以 App Store Connect 为准，这里只决定商品拉不到时怎么向用户解释。
enum ManagedConnectionSalesRegion {
    static let storefrontCountryCodes: Set<String> = ["CHN"]

    /// 读不到商店地区时返回 nil，调用方按「暂时不可用」处理，不误报为地区限制。
    static func isSold(inStorefront countryCode: String?) -> Bool? {
        guard let countryCode, !countryCode.isEmpty else { return nil }
        return storefrontCountryCodes.contains(countryCode.uppercased())
    }
}

struct ManagedConnectionProduct: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let displayPrice: String
    let displayPeriod: String
    let isEligibleForTrial: Bool
    let displayTrialPeriod: String?
    /// 不从带币种符号和分隔符的本地化展示文案反推金额或周期。
    var billing: Billing? = nil

    struct Billing: Equatable, Sendable {
        let price: Decimal
        let priceFormatStyle: Decimal.FormatStyle.Currency
        let unit: Product.SubscriptionPeriod.Unit
        let value: Int

        func matchesPeriod(for productID: String) -> Bool {
            guard value == 1 else { return false }
            return (productID == ManagedConnectionProductID.monthly && unit == .month)
                || (productID == ManagedConnectionProductID.annual && unit == .year)
        }
    }

    func annualSavings(comparedTo monthly: ManagedConnectionProduct) -> String? {
        guard id == ManagedConnectionProductID.annual,
              monthly.id == ManagedConnectionProductID.monthly,
              let year = billing, year.matchesPeriod(for: id),
              let month = monthly.billing, month.matchesPeriod(for: monthly.id),
              year.price > 0, month.price > 0,
              !year.priceFormatStyle.currencyCode.isEmpty,
              year.priceFormatStyle.currencyCode == month.priceFormatStyle.currencyCode else { return nil }
        let savings = month.price * 12 - year.price
        guard savings > 0 else { return nil }
        return year.priceFormatStyle.format(savings)
    }
}

private extension Product {
    var managedConnectionBilling: ManagedConnectionProduct.Billing? {
        guard let period = subscription?.subscriptionPeriod else { return nil }
        let billing = ManagedConnectionProduct.Billing(
            price: price, priceFormatStyle: priceFormatStyle, unit: period.unit, value: period.value
        )
        return billing.matchesPeriod(for: id) ? billing : nil
    }
}

struct ManagedConnectionTransactionEvidence: Equatable, Sendable {
    let transactionID: UInt64
    let productID: String
    let signedTransaction: String
}

enum ManagedConnectionPurchaseOutcome: Equatable, Sendable {
    case success(ManagedConnectionTransactionEvidence)
    case pending
    case cancelled
    case unverified
}

enum ManagedConnectionCurrentEntitlementOutcome: Equatable, Sendable {
    case none
    case verified(ManagedConnectionTransactionEvidence)
    case unverified
}

enum ManagedConnectionLapse: Sendable {
    case expired, revoked
}

enum ManagedConnectionTransactionUpdate: Equatable, Sendable {
    case verified(ManagedConnectionTransactionEvidence)
    case unverified
}

protocol ManagedConnectionStoreKitClient: Sendable {
    func products() async throws -> [ManagedConnectionProduct]
    func storefrontUpdates() -> AsyncStream<Void>
    /// 当前 App Store 地区的 ISO 3166-1 alpha-3 代码，例如 CHN；读不到时为 nil。
    func storefrontCountryCode() async -> String?
    func purchase(productID: String, expected: ManagedConnectionProduct?) async throws -> ManagedConnectionPurchaseOutcome
    func currentEntitlement(productID: String) async -> ManagedConnectionCurrentEntitlementOutcome
    func latestLapse() async -> ManagedConnectionLapse?
    func transactionUpdates() -> AsyncStream<ManagedConnectionTransactionUpdate>
    func signedAppTransaction() async throws -> String
    func finish(transactionID: UInt64) async
    func syncPurchases() async throws
}

actor LiveManagedConnectionStoreKitClient: ManagedConnectionStoreKitClient {
    private var unfinishedTransactions: [UInt64: Transaction] = [:]

    func products() async throws -> [ManagedConnectionProduct] {
        let products = try await Product.products(for: ManagedConnectionProductID.all)

        var result: [ManagedConnectionProduct] = []
        for product in products {
            if let offer = await offer(for: product) { result.append(offer) }
        }
        return result.sorted { lhs, rhs in
            ManagedConnectionProductID.all.firstIndex(of: lhs.id) ?? .max
                < ManagedConnectionProductID.all.firstIndex(of: rhs.id) ?? .max
        }
    }

    private func offer(for product: Product) async -> ManagedConnectionProduct? {
        guard let subscription = product.subscription,
              let billing = product.managedConnectionBilling else { return nil }
        let eligible = await subscription.isEligibleForIntroOffer
        let trial = subscription.introductoryOffer.flatMap { offer in
            ManagedConnectionTrialEligibility.isFreeTrial(eligible: eligible, paymentMode: offer.paymentMode)
                ? Self.displayPeriod(offer.period, product: product) : nil
        }
        return ManagedConnectionProduct(
            id: product.id,
            displayName: product.displayName,
            displayPrice: product.displayPrice,
            displayPeriod: billing.unit.formatted(product.subscriptionPeriodUnitFormatStyle),
            isEligibleForTrial: trial != nil,
            displayTrialPeriod: trial,
            billing: billing
        )
    }

    nonisolated func storefrontUpdates() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let listener = Task {
                for await _ in Storefront.updates {
                    // StoreKit 商品包含商店地区对应的价格和优惠资格，地区变化后通知上层重新加载。
                    continuation.yield(())
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                listener.cancel()
            }
        }
    }

    func storefrontCountryCode() async -> String? {
        await Storefront.current?.countryCode
    }

    func purchase(productID: String, expected: ManagedConnectionProduct?) async throws -> ManagedConnectionPurchaseOutcome {
        guard let product = try await Product.products(for: [productID]).first,
              product.id == productID, product.managedConnectionBilling != nil else {
            throw ManagedConnectionStoreKitError.productUnavailable
        }

        // 页面打开后商店地区、价格或试用资格可能改变。让用户看过新报价再确认。
        guard let expected, await offer(for: product) == expected else {
            throw ManagedConnectionStoreKitError.offerChanged
        }
        switch try await product.purchase() {
        case .success(let verification):
            return purchaseOutcome(from: verification)
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .unverified
        }
    }

    func purchaseOutcome(from verification: VerificationResult<Transaction>) -> ManagedConnectionPurchaseOutcome {
        guard case .verified(let transaction) = verification else {
            return .unverified
        }
        // StoreKit 可能重放已过期的旧交易；过期不等于签名无效。
        // 与交易监听保持一致，交给服务端判断权益，再结束已确认的交易。
        unfinishedTransactions[transaction.id] = transaction
        return .success(Self.evidence(from: verification, transaction: transaction))
    }

    func currentEntitlement(productID: String) async -> ManagedConnectionCurrentEntitlementOutcome {
        if #available(iOS 18.4, macCatalyst 18.4, *) {
            for await verification in Transaction.currentEntitlements(for: productID) {
                return currentOutcome(from: verification)
            }
            return .none
        }

        // 项目最低支持 iOS 18.0；18.4 之前没有新的 per-product 序列 API。
        // 旧系统只查询两个固定商品之一，不遍历 App 的其他交易。
        guard let verification = await Transaction.currentEntitlement(for: productID) else {
            return .none
        }
        return currentOutcome(from: verification)
    }

    /// 当前权益列表为空时，只用 Apple 验证过的最近记录解释上次订阅如何结束。
    /// 历史交易不会授予访问权限，也不会触发 finish 或自动购买。
    func latestLapse() async -> ManagedConnectionLapse? {
        var latest: Transaction?
        for id in ManagedConnectionProductID.all {
            guard case .verified(let transaction) = await Transaction.latest(for: id),
                  transaction.productID == id, !transaction.isUpgraded else { continue }
            if let latest, latest.purchaseDate >= transaction.purchaseDate { continue }
            latest = transaction
        }
        guard let latest else { return nil }
        if latest.revocationDate != nil { return .revoked }
        if let expiry = latest.expirationDate, expiry <= Date() { return .expired }
        return nil
    }

    nonisolated func transactionUpdates() -> AsyncStream<ManagedConnectionTransactionUpdate> {
        AsyncStream { continuation in
            let listener = Task {
                for await verification in Transaction.updates {
                    switch verification {
                    case .verified(let transaction):
                        guard ManagedConnectionProductID.all.contains(transaction.productID) else {
                            continue
                        }
                        await rememberUnfinished(transaction)
                        continuation.yield(
                            .verified(Self.evidence(from: verification, transaction: transaction))
                        )
                    case .unverified(let transaction, _):
                        guard ManagedConnectionProductID.all.contains(transaction.productID) else {
                            continue
                        }
                        continuation.yield(.unverified)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                listener.cancel()
            }
        }
    }

    private func rememberUnfinished(_ transaction: Transaction) {
        unfinishedTransactions[transaction.id] = transaction
    }

    private func currentOutcome(
        from verification: VerificationResult<Transaction>
    ) -> ManagedConnectionCurrentEntitlementOutcome {
        guard case .verified(let transaction) = verification,
              transaction.revocationDate == nil,
              !transaction.isUpgraded
        else {
            return .unverified
        }
        // currentEntitlements 已按 StoreKit 的订阅状态筛选，并会返回宽限期交易。
        // 宽限期内原服务期可能已过，不能再次按 expirationDate 把它降为无权益。
        // 冷启动可能恢复到尚未 finish 的已验证交易；服务端授权后再幂等 finish。
        unfinishedTransactions[transaction.id] = transaction
        return .verified(Self.evidence(from: verification, transaction: transaction))
    }

    func signedAppTransaction() async throws -> String {
        let verification = try await AppTransaction.shared
        guard case .verified = verification else {
            throw ManagedConnectionStoreKitError.unverifiedAppTransaction
        }
        return verification.jwsRepresentation
    }

    func finish(transactionID: UInt64) async {
        guard let transaction = unfinishedTransactions.removeValue(forKey: transactionID) else { return }
        await transaction.finish()
    }

    func syncPurchases() async throws {
        try await StoreKit.AppStore.sync()
    }

    private static func evidence(
        from verification: VerificationResult<Transaction>,
        transaction: Transaction
    ) -> ManagedConnectionTransactionEvidence {
        ManagedConnectionTransactionEvidence(
            transactionID: transaction.id,
            productID: transaction.productID,
            signedTransaction: verification.jwsRepresentation
        )
    }

    private static func displayPeriod(
        _ period: Product.SubscriptionPeriod,
        product: Product
    ) -> String {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let components = DateComponents(subscriptionPeriod: period)
        let calendar = Calendar(identifier: .gregorian)
        guard let end = calendar.date(byAdding: components, to: start) else {
            return period.unit.formatted(product.subscriptionPeriodUnitFormatStyle)
        }
        return (start..<end).formatted(product.subscriptionPeriodFormatStyle)
    }
}

enum ManagedConnectionTrialEligibility {
    static func isFreeTrial(
        eligible: Bool,
        paymentMode: Product.SubscriptionOffer.PaymentMode?
    ) -> Bool {
        eligible && paymentMode == .freeTrial
    }
}

enum ManagedConnectionStoreKitError: LocalizedError {
    case productUnavailable
    case offerChanged
    case unverifiedAppTransaction

    var errorDescription: String? {
        switch self {
        case .offerChanged:
            return L10n.text("ui.relay_offer_changed")
        case .productUnavailable:
            return L10n.text("ui.managed_subscription_product_unavailable")
        case .unverifiedAppTransaction:
            return L10n.text("ui.managed_subscription_unverified")
        }
    }
}
