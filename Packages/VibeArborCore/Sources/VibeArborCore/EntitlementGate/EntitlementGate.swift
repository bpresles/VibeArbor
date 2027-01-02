import Foundation
import Observation
import StoreKit
import VibeArborContracts

/// Summary of a StoreKit 2 product suitable for display in paywall UI and tests.
public struct EntitlementProductSummary: Sendable, Identifiable, Equatable {
    public let id: String
    public let displayName: String
    public let description: String
    public let displayPrice: String
    public let price: Decimal?
    public let introTrialLabel: String?
    public let isLifetime: Bool
    public let isEligibleForIntroOffer: Bool

    public init(
        id: String,
        displayName: String,
        description: String,
        displayPrice: String,
        price: Decimal? = nil,
        introTrialLabel: String? = nil,
        isLifetime: Bool = false,
        isEligibleForIntroOffer: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.displayPrice = displayPrice
        self.price = price
        self.introTrialLabel = introTrialLabel
        self.isLifetime = isLifetime
        self.isEligibleForIntroOffer = !isLifetime && isEligibleForIntroOffer && introTrialLabel != nil
    }

    /// Computes the rounded annual savings percentage versus 12 monthly payments (`1...99`),
    /// returning `nil` if either price is non-positive or if the yearly plan is not cheaper.
    public static func annualSavingsPercent(monthlyPrice: Decimal, yearlyPrice: Decimal) -> Int? {
        let zero = Decimal.zero
        guard !monthlyPrice.isNaN, !yearlyPrice.isNaN, monthlyPrice > zero, yearlyPrice > zero else {
            return nil
        }
        let annualizedMonthly = monthlyPrice * Decimal(12)
        guard yearlyPrice < annualizedMonthly else {
            return nil
        }
        let rawPercent = ((annualizedMonthly - yearlyPrice) / annualizedMonthly) * Decimal(100)
        var source = rawPercent
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 0, .plain)
        let intValue = NSDecimalNumber(decimal: rounded).intValue
        guard (1...99).contains(intValue) else {
            return nil
        }
        return intValue
    }
}

/// Platform-neutral snapshot of a StoreKit 2 transaction used by `EntitlementResolver`.
public struct EntitlementTransactionSnapshot: Sendable, Equatable {
    public let productID: String
    public let isRevoked: Bool
    public let isVerified: Bool
    public let isIntroductoryFreeTrial: Bool
    public let isInBillingGracePeriod: Bool
    public let expirationDate: Date?
    public let willAutoRenew: Bool
    public let purchaseDate: Date

    public init(
        productID: String,
        isRevoked: Bool = false,
        isVerified: Bool = true,
        isIntroductoryFreeTrial: Bool = false,
        isInBillingGracePeriod: Bool = false,
        expirationDate: Date? = nil,
        willAutoRenew: Bool = false,
        purchaseDate: Date = Date()
    ) {
        self.productID = productID
        self.isRevoked = isRevoked
        self.isVerified = isVerified
        self.isIntroductoryFreeTrial = isIntroductoryFreeTrial
        self.isInBillingGracePeriod = isInBillingGracePeriod
        self.expirationDate = expirationDate
        self.willAutoRenew = willAutoRenew
        self.purchaseDate = purchaseDate
    }
}

/// Result of attempting a StoreKit 2 purchase.
public enum EntitlementPurchaseOutcome: Sendable, Equatable {
    case purchased
    case pending
    case userCancelled
    case unverified
    case failed(String)
}

/// Abstraction over StoreKit 2 APIs enabling deterministic unit tests without StoreKit host setup.
public protocol StoreKitEntitlementBacking: Sendable {
    func loadProducts() async throws -> [EntitlementProductSummary]
    func currentTransactionSnapshots() async -> [EntitlementTransactionSnapshot]
    func purchase(productID: String) async -> EntitlementPurchaseOutcome
    func restorePurchases() async throws
    func transactionUpdatesStream() -> AsyncStream<Void>
}

/// Live StoreKit 2 backing using `Product`, `Transaction`, `Product.SubscriptionInfo`, and `AppStore`.
public struct LiveStoreKitEntitlementBacking: StoreKitEntitlementBacking {
    public init() {}

    public func loadProducts() async throws -> [EntitlementProductSummary] {
        let productIDs = VibeArborProductID.allCases.map(\.rawValue)
        let storeProducts = try await Product.products(for: productIDs)
        let orderLookup = Dictionary(
            uniqueKeysWithValues: VibeArborProductID.allCases.enumerated().map { ($1.rawValue, $0) }
        )

        let sortedProducts = storeProducts.sorted {
            (orderLookup[$0.id] ?? Int.max) < (orderLookup[$1.id] ?? Int.max)
        }
        var summaries: [EntitlementProductSummary] = []
        summaries.reserveCapacity(sortedProducts.count)
        for product in sortedProducts {
            let isLifetime = product.id == VibeArborProductID.lifetime.rawValue || product.type == .nonConsumable
            let rawTrialLabel = Self.formatIntroTrialLabel(for: product.subscription?.introductoryOffer)
            let eligible: Bool
            if let subscription = product.subscription, rawTrialLabel != nil {
                eligible = await subscription.isEligibleForIntroOffer
            } else {
                eligible = false
            }
            summaries.append(
                EntitlementProductSummary(
                    id: product.id,
                    displayName: product.displayName,
                    description: product.description,
                    displayPrice: product.displayPrice,
                    price: product.price,
                    introTrialLabel: eligible ? rawTrialLabel : nil,
                    isLifetime: isLifetime,
                    isEligibleForIntroOffer: eligible
                )
            )
        }
        return summaries
    }

    public func currentTransactionSnapshots() async -> [EntitlementTransactionSnapshot] {
        var verificationsByTransactionID: [UInt64: (transaction: StoreKit.Transaction, isVerified: Bool)] = [:]
        var subscriptionGroupIDs: Set<String> = []

        func record(_ verification: VerificationResult<StoreKit.Transaction>) {
            switch verification {
            case let .verified(transaction):
                verificationsByTransactionID[transaction.id] = (transaction, true)
                if let groupID = transaction.subscriptionGroupID {
                    subscriptionGroupIDs.insert(groupID)
                }
            case let .unverified(transaction, _):
                if verificationsByTransactionID[transaction.id] == nil {
                    verificationsByTransactionID[transaction.id] = (transaction, false)
                }
                if let groupID = transaction.subscriptionGroupID {
                    subscriptionGroupIDs.insert(groupID)
                }
            }
        }

        if #available(iOS 18.4, macOS 15.4, *) {
            for productID in VibeArborProductID.allCases.map(\.rawValue) {
                for await verification in Transaction.currentEntitlements(for: productID) {
                    record(verification)
                }
            }
        } else {
            for await verification in Transaction.currentEntitlements {
                record(verification)
            }
        }

        // Also inspect latest transaction per product so expired or revoked subscriptions
        // resolve accurately to `.subscriptionExpired` / `.revoked` rather than `.trialNotStarted`.
        for productID in VibeArborProductID.allCases.map(\.rawValue) {
            if let latest = await Transaction.latest(for: productID) {
                record(latest)
            }
        }

        var willAutoRenewByOriginalID: [UInt64: Bool] = [:]
        var inGracePeriodByOriginalID: [UInt64: Bool] = [:]
        for groupID in subscriptionGroupIDs {
            if let statuses = try? await Product.SubscriptionInfo.status(for: groupID) {
                for status in statuses {
                    record(status.transaction)
                    let isInGracePeriod = status.state == .inGracePeriod
                    let transactionOriginalID: UInt64
                    switch status.transaction {
                    case let .verified(transaction):
                        transactionOriginalID = transaction.originalID
                    case let .unverified(transaction, _):
                        transactionOriginalID = transaction.originalID
                    }
                    inGracePeriodByOriginalID[transactionOriginalID] =
                        (inGracePeriodByOriginalID[transactionOriginalID] ?? false) || isInGracePeriod

                    if case let .verified(renewalInfo) = status.renewalInfo {
                        willAutoRenewByOriginalID[renewalInfo.originalTransactionID] = renewalInfo.willAutoRenew
                        inGracePeriodByOriginalID[renewalInfo.originalTransactionID] =
                            (inGracePeriodByOriginalID[renewalInfo.originalTransactionID] ?? false) || isInGracePeriod
                    }
                }
            }
        }

        return verificationsByTransactionID.values.map { entry in
            let transaction = entry.transaction
            let isTrial = transaction.offer?.type == .introductory
                && transaction.offer?.paymentMode == .freeTrial
            let willAutoRenew = willAutoRenewByOriginalID[transaction.originalID] ?? false
            let isInBillingGracePeriod = inGracePeriodByOriginalID[transaction.originalID] ?? false

            return EntitlementTransactionSnapshot(
                productID: transaction.productID,
                isRevoked: transaction.revocationDate != nil,
                isVerified: entry.isVerified,
                isIntroductoryFreeTrial: isTrial,
                isInBillingGracePeriod: isInBillingGracePeriod,
                expirationDate: transaction.expirationDate,
                willAutoRenew: willAutoRenew,
                purchaseDate: transaction.purchaseDate
            )
        }
    }

    public func purchase(productID: String) async -> EntitlementPurchaseOutcome {
        do {
            let products = try await Product.products(for: [productID])
            guard let product = products.first else {
                return .failed("Product '\(productID)' is not available.")
            }

            let result = try await product.purchase()
            switch result {
            case let .success(verification):
                switch verification {
                case let .verified(transaction):
                    await transaction.finish()
                    return .purchased
                case .unverified:
                    return .unverified
                }
            case .userCancelled:
                return .userCancelled
            case .pending:
                return .pending
            @unknown default:
                return .failed("Unknown purchase result.")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public func restorePurchases() async throws {
        try await AppStore.sync()
    }

    public func transactionUpdatesStream() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                for await verification in Transaction.updates {
                    if case let .verified(transaction) = verification {
                        await transaction.finish()
                    }
                    continuation.yield(())
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private static func formatIntroTrialLabel(for offer: Product.SubscriptionOffer?) -> String? {
        guard let offer, offer.type == .introductory, offer.paymentMode == .freeTrial else {
            return nil
        }
        let periods = max(1, offer.periodCount)
        let totalUnits = offer.period.value * periods
        switch offer.period.unit {
        case .day:
            return "\(totalUnits)-day free trial"
        case .week:
            return "\(totalUnits * 7)-day free trial"
        case .month:
            return totalUnits == 1 ? "1-month free trial" : "\(totalUnits)-month free trial"
        case .year:
            return totalUnits == 1 ? "1-year free trial" : "\(totalUnits)-year free trial"
        @unknown default:
            return "Free trial"
        }
    }
}

/// Pure deterministic entitlement resolver mapping transaction snapshots to `EntitlementStatus`.
public enum EntitlementResolver {
    private static let subscriptionProductIDs: Set<String> = [
        VibeArborProductID.monthly.rawValue,
        VibeArborProductID.yearly.rawValue,
    ]

    public static func resolve(
        snapshots: [EntitlementTransactionSnapshot],
        now: Date = Date()
    ) -> EntitlementStatus {
        guard !snapshots.isEmpty else {
            return .readAndExportOnly(reason: .trialNotStarted)
        }

        // 1. Any verified, non-revoked lifetime unlock supersedes all other states.
        let hasLifetime = snapshots.contains {
            $0.isVerified
                && !$0.isRevoked
                && $0.productID == VibeArborProductID.lifetime.rawValue
        }
        if hasLifetime {
            return .lifetimeUnlocked
        }

        // 2. Any verified, non-revoked subscription with expirationDate > now
        //    or currently in StoreKit 2 billing grace period (`isInBillingGracePeriod`).
        //    Even when `willAutoRenew == false` (early cancellation), full access is retained
        //    until `expirationDate`.
        let activeSubscriptions = snapshots.compactMap { snapshot -> (EntitlementTransactionSnapshot, Date)? in
            guard snapshot.isVerified,
                  !snapshot.isRevoked,
                  subscriptionProductIDs.contains(snapshot.productID)
            else {
                return nil
            }
            if let expirationDate = snapshot.expirationDate {
                guard expirationDate > now || snapshot.isInBillingGracePeriod else {
                    return nil
                }
                return (snapshot, expirationDate)
            }
            if snapshot.isInBillingGracePeriod {
                return (snapshot, now)
            }
            return nil
        }

        if let bestActive = activeSubscriptions.max(by: { lhs, rhs in
            if lhs.1 != rhs.1 {
                return lhs.1 < rhs.1
            }
            return lhs.0.purchaseDate < rhs.0.purchaseDate
        }) {
            let (snapshot, expirationDate) = bestActive
            if snapshot.isIntroductoryFreeTrial {
                return .activeTrial(
                    productID: snapshot.productID,
                    expirationDate: expirationDate,
                    willAutoRenew: snapshot.willAutoRenew
                )
            }
            return .activeSubscription(
                productID: snapshot.productID,
                expirationDate: expirationDate,
                willAutoRenew: snapshot.willAutoRenew
            )
        }

        // 3. Any verified, non-revoked subscription whose expirationDate <= now.
        let hasExpiredSubscription = snapshots.contains { snapshot in
            snapshot.isVerified
                && !snapshot.isRevoked
                && subscriptionProductIDs.contains(snapshot.productID)
                && (snapshot.expirationDate.map { $0 <= now } ?? false)
        }
        if hasExpiredSubscription {
            return .readAndExportOnly(reason: .subscriptionExpired)
        }

        // 4. Any revoked transaction when no valid entitlement exists.
        if snapshots.contains(where: \.isRevoked) {
            return .readAndExportOnly(reason: .revoked)
        }

        // 5. Any unverified transaction when no valid entitlement exists.
        if snapshots.contains(where: { !$0.isVerified }) {
            return .readAndExportOnly(reason: .unverified)
        }

        // 6. Fallback when no known entitlement snapshot applies.
        return .readAndExportOnly(reason: .trialNotStarted)
    }
}

/// Main-actor observable gate coordinating StoreKit 2 products, purchases, and `EntitlementStatus`.
@MainActor
@Observable
public final class EntitlementGate {
    public private(set) var status: EntitlementStatus
    public private(set) var products: [EntitlementProductSummary] = []
    public private(set) var isLoading: Bool = false
    public private(set) var lastError: String?

    public var canMutate: Bool { status.canMutate }
    public var canExecute: Bool { status.canExecute }
    public var isReadOnly: Bool { status.isReadOnly }

    /// Annual discount percentage relative to 12 monthly payments, derived from loaded StoreKit prices.
    public var annualSavingsPercent: Int? {
        guard let monthlyPrice = products.first(where: { $0.id == VibeArborProductID.monthly.rawValue })?.price,
              let yearlyPrice = products.first(where: { $0.id == VibeArborProductID.yearly.rawValue })?.price
        else {
            return nil
        }
        return EntitlementProductSummary.annualSavingsPercent(
            monthlyPrice: monthlyPrice,
            yearlyPrice: yearlyPrice
        )
    }

    private let backing: any StoreKitEntitlementBacking
    private var listenerTask: Task<Void, Never>?
    private var lastResolvedStatus: EntitlementStatus

    #if DEBUG
    private var debugOverrideStatus: EntitlementStatus?
    private var debugOverrideProducts: [EntitlementProductSummary]?
    #endif

    public init(
        backing: any StoreKitEntitlementBacking = LiveStoreKitEntitlementBacking(),
        initialStatus: EntitlementStatus = .readAndExportOnly(reason: .trialNotStarted)
    ) {
        self.backing = backing
        self.status = initialStatus
        self.lastResolvedStatus = initialStatus
    }

    public func startTransactionListener() {
        guard listenerTask == nil else {
            return
        }
        let stream = backing.transactionUpdatesStream()
        listenerTask = Task { [weak self] in
            for await _ in stream {
                if Task.isCancelled {
                    break
                }
                await self?.refreshEntitlements()
            }
        }
    }

    public func stopTransactionListener() {
        listenerTask?.cancel()
        listenerTask = nil
    }

    public func refreshAll() async {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        #if DEBUG
        if let debugOverrideProducts {
            products = debugOverrideProducts
            await refreshEntitlements()
            return
        }
        #endif

        do {
            products = try await backing.loadProducts()
        } catch {
            lastError = error.localizedDescription
        }

        await refreshEntitlements()
    }

    public func refreshEntitlements(now: Date = Date()) async {
        let snapshots = await backing.currentTransactionSnapshots()
        let resolved = EntitlementResolver.resolve(snapshots: snapshots, now: now)
        lastResolvedStatus = resolved

        #if DEBUG
        if let debugOverrideStatus {
            status = debugOverrideStatus
            return
        }
        #endif

        status = resolved
    }

    @discardableResult
    public func purchase(productID: String) async -> EntitlementPurchaseOutcome {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        let outcome = await backing.purchase(productID: productID)
        switch outcome {
        case .purchased:
            await refreshProductsAfterEntitlementChange()
            await refreshEntitlements()
        case .unverified:
            lastError = "Purchase could not be verified by the App Store."
        case let .failed(message):
            lastError = message
        case .pending, .userCancelled:
            break
        }
        return outcome
    }

    public func restorePurchases() async {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        do {
            try await backing.restorePurchases()
            await refreshProductsAfterEntitlementChange()
            await refreshEntitlements()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func refreshProductsAfterEntitlementChange() async {
        #if DEBUG
        if let debugOverrideProducts {
            products = debugOverrideProducts
            return
        }
        #endif
        if let refreshed = try? await backing.loadProducts() {
            products = refreshed
        }
    }

    #if DEBUG
    public func setDebugOverrideStatus(_ override: EntitlementStatus?) {
        debugOverrideStatus = override
        if let override {
            status = override
        } else {
            status = lastResolvedStatus
            Task { [weak self] in
                await self?.refreshEntitlements()
            }
        }
    }

    public func setDebugOverrideProducts(_ override: [EntitlementProductSummary]?) {
        debugOverrideProducts = override
        if let override {
            products = override
        } else {
            Task { [weak self] in
                await self?.refreshAll()
            }
        }
    }
    #endif
}
