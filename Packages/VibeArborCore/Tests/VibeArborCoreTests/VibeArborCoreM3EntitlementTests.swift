import Darwin
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M3-B Entitlements & WorkspaceExporter")
struct VibeArborCoreM3EntitlementTests {
    // MARK: - Mock StoreKit Backing

    private actor MockStoreKitState {
        var products: [EntitlementProductSummary] = [
            EntitlementProductSummary(
                id: VibeArborProductID.yearly.rawValue,
                displayName: "VibeArbor Pro Yearly",
                description: "Annual subscription with a 14-day free introductory trial.",
                displayPrice: "99,99 €",
                price: Decimal(string: "99.99")!,
                introTrialLabel: "14-day free trial",
                isLifetime: false
            ),
            EntitlementProductSummary(
                id: VibeArborProductID.monthly.rawValue,
                displayName: "VibeArbor Pro Monthly",
                description: "Monthly subscription with a 14-day free introductory trial.",
                displayPrice: "9,99 €",
                price: Decimal(string: "9.99")!,
                introTrialLabel: "14-day free trial",
                isLifetime: false
            ),
            EntitlementProductSummary(
                id: VibeArborProductID.lifetime.rawValue,
                displayName: "VibeArbor Pro Lifetime",
                description: "One-time purchase for perpetual access to VibeArbor Pro.",
                displayPrice: "299,99 €",
                price: Decimal(string: "299.99")!,
                introTrialLabel: nil,
                isLifetime: true
            ),
        ]
        var snapshots: [EntitlementTransactionSnapshot] = []
        var nextPurchaseOutcome: EntitlementPurchaseOutcome = .purchased
        var purchaseErrorSnapshots: [EntitlementTransactionSnapshot]?
        var restoreSnapshots: [EntitlementTransactionSnapshot]?
        var restoreError: Error?
        var loadProductsError: Error?
        var purchaseHistory: [String] = []
        var restoreCallCount = 0
        var streamContinuation: AsyncStream<Void>.Continuation?

        func setSnapshots(_ value: [EntitlementTransactionSnapshot]) {
            snapshots = value
        }

        func setProducts(_ value: [EntitlementProductSummary]) {
            products = value
        }

        func setNextPurchaseOutcome(
            _ outcome: EntitlementPurchaseOutcome,
            resultingSnapshots: [EntitlementTransactionSnapshot]? = nil
        ) {
            nextPurchaseOutcome = outcome
            purchaseErrorSnapshots = resultingSnapshots
        }

        func setRestoreBehavior(
            snapshots: [EntitlementTransactionSnapshot]? = nil,
            error: Error? = nil
        ) {
            restoreSnapshots = snapshots
            restoreError = error
        }

        func setStreamContinuation(_ continuation: AsyncStream<Void>.Continuation) {
            streamContinuation = continuation
        }

        func emitTransactionUpdate() {
            streamContinuation?.yield(())
        }

        func finishStream() {
            streamContinuation?.finish()
        }

        func performLoadProducts() throws -> [EntitlementProductSummary] {
            if let loadProductsError {
                throw loadProductsError
            }
            return products
        }

        func performPurchase(productID: String) -> EntitlementPurchaseOutcome {
            purchaseHistory.append(productID)
            if let resulting = purchaseErrorSnapshots {
                snapshots = resulting
            }
            return nextPurchaseOutcome
        }

        func performRestore() throws {
            restoreCallCount += 1
            if let restoreError {
                throw restoreError
            }
            if let restoreSnapshots {
                snapshots = restoreSnapshots
            }
        }
    }

    private final class MockStoreKitBacking: StoreKitEntitlementBacking, @unchecked Sendable {
        let state = MockStoreKitState()

        func loadProducts() async throws -> [EntitlementProductSummary] {
            try await state.performLoadProducts()
        }

        func currentTransactionSnapshots() async -> [EntitlementTransactionSnapshot] {
            await state.snapshots
        }

        func purchase(productID: String) async -> EntitlementPurchaseOutcome {
            await state.performPurchase(productID: productID)
        }

        func restorePurchases() async throws {
            try await state.performRestore()
        }

        func transactionUpdatesStream() -> AsyncStream<Void> {
            AsyncStream { continuation in
                Task {
                    await state.setStreamContinuation(continuation)
                }
            }
        }
    }

    private enum MockError: Error, LocalizedError {
        case syncFailed

        var errorDescription: String? {
            "App Store sync failed"
        }
    }

    // MARK: - EntitlementResolver Tests

    @Test("Fresh install with no transactions resolves to trialNotStarted read-only")
    func freshInstallReadOnly() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let status = EntitlementResolver.resolve(snapshots: [], now: now)

        #expect(status == .readAndExportOnly(reason: .trialNotStarted))
        #expect(status.canMutate == false)
        #expect(status.canExecute == false)
        #expect(status.isReadOnly == true)
    }

    @Test("Active 14-day introductory trial with auto-renew enabled grants full access")
    func activeTrialWithAutoRenew() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = now.addingTimeInterval(14 * 86_400)
        let snapshot = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.yearly.rawValue,
            isRevoked: false,
            isVerified: true,
            isIntroductoryFreeTrial: true,
            expirationDate: expiry,
            willAutoRenew: true,
            purchaseDate: now
        )

        let status = EntitlementResolver.resolve(snapshots: [snapshot], now: now)
        #expect(
            status == .activeTrial(
                productID: VibeArborProductID.yearly.rawValue,
                expirationDate: expiry,
                willAutoRenew: true
            )
        )
        #expect(status.canMutate == true)
        #expect(status.canExecute == true)
        #expect(status.isReadOnly == false)
    }

    @Test("Early-cancelled 14-day trial (willAutoRenew == false) retains full access until expirationDate")
    func earlyCancelledTrialRetainsFullAccess() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let purchaseDate = now.addingTimeInterval(-2 * 86_400)
        let expiry = now.addingTimeInterval(12 * 86_400)
        let snapshot = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.monthly.rawValue,
            isRevoked: false,
            isVerified: true,
            isIntroductoryFreeTrial: true,
            expirationDate: expiry,
            willAutoRenew: false,
            purchaseDate: purchaseDate
        )

        let status = EntitlementResolver.resolve(snapshots: [snapshot], now: now)
        #expect(
            status == .activeTrial(
                productID: VibeArborProductID.monthly.rawValue,
                expirationDate: expiry,
                willAutoRenew: false
            )
        )
        #expect(status.canMutate == true)
        #expect(status.canExecute == true)
        #expect(status.isReadOnly == false)
    }

    @Test("Active paid subscription grants full access and prefers latest expiration")
    func activePaidSubscription() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let monthlyExpiry = now.addingTimeInterval(10 * 86_400)
        let yearlyExpiry = now.addingTimeInterval(300 * 86_400)

        let snapshots = [
            EntitlementTransactionSnapshot(
                productID: VibeArborProductID.monthly.rawValue,
                isIntroductoryFreeTrial: false,
                expirationDate: monthlyExpiry,
                willAutoRenew: false,
                purchaseDate: now.addingTimeInterval(-20 * 86_400)
            ),
            EntitlementTransactionSnapshot(
                productID: VibeArborProductID.yearly.rawValue,
                isIntroductoryFreeTrial: false,
                expirationDate: yearlyExpiry,
                willAutoRenew: true,
                purchaseDate: now.addingTimeInterval(-1 * 86_400)
            ),
        ]

        let status = EntitlementResolver.resolve(snapshots: snapshots, now: now)
        #expect(
            status == .activeSubscription(
                productID: VibeArborProductID.yearly.rawValue,
                expirationDate: yearlyExpiry,
                willAutoRenew: true
            )
        )
        #expect(status.canMutate == true)
        #expect(status.canExecute == true)
    }

    @Test("Expired trial or subscription transitions to subscriptionExpired read-only")
    func expiredSubscriptionAndBoundary() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let pastExpired = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.yearly.rawValue,
            isIntroductoryFreeTrial: true,
            expirationDate: now.addingTimeInterval(-1),
            willAutoRenew: false,
            purchaseDate: now.addingTimeInterval(-14 * 86_400)
        )
        #expect(
            EntitlementResolver.resolve(snapshots: [pastExpired], now: now)
                == .readAndExportOnly(reason: .subscriptionExpired)
        )

        let exactBoundary = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.monthly.rawValue,
            isIntroductoryFreeTrial: false,
            expirationDate: now,
            willAutoRenew: false,
            purchaseDate: now.addingTimeInterval(-30 * 86_400)
        )
        let boundaryStatus = EntitlementResolver.resolve(snapshots: [exactBoundary], now: now)
        #expect(boundaryStatus == .readAndExportOnly(reason: .subscriptionExpired))
        #expect(boundaryStatus.isReadOnly == true)
    }

    @Test("Lifetime unlock supersedes expired or revoked subscriptions")
    func lifetimeSupersedesExpiredAndRevoked() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshots = [
            EntitlementTransactionSnapshot(
                productID: VibeArborProductID.monthly.rawValue,
                isRevoked: false,
                isVerified: true,
                expirationDate: now.addingTimeInterval(-86_400),
                purchaseDate: now.addingTimeInterval(-35 * 86_400)
            ),
            EntitlementTransactionSnapshot(
                productID: VibeArborProductID.yearly.rawValue,
                isRevoked: true,
                isVerified: true,
                expirationDate: now.addingTimeInterval(100 * 86_400),
                purchaseDate: now.addingTimeInterval(-10 * 86_400)
            ),
            EntitlementTransactionSnapshot(
                productID: VibeArborProductID.lifetime.rawValue,
                isRevoked: false,
                isVerified: true,
                expirationDate: nil,
                willAutoRenew: false,
                purchaseDate: now
            ),
        ]

        let status = EntitlementResolver.resolve(snapshots: snapshots, now: now)
        #expect(status == .lifetimeUnlocked)
        #expect(status.canMutate == true)
        #expect(status.canExecute == true)
    }

    @Test("Revoked and unverified transactions resolve to read-only with exact reasons")
    func revokedAndUnverifiedTransactions() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let revoked = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.lifetime.rawValue,
            isRevoked: true,
            isVerified: true,
            purchaseDate: now
        )
        #expect(
            EntitlementResolver.resolve(snapshots: [revoked], now: now)
                == .readAndExportOnly(reason: .revoked)
        )

        let unverified = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.yearly.rawValue,
            isRevoked: false,
            isVerified: false,
            expirationDate: now.addingTimeInterval(365 * 86_400),
            purchaseDate: now
        )
        #expect(
            EntitlementResolver.resolve(snapshots: [unverified], now: now)
                == .readAndExportOnly(reason: .unverified)
        )
    }

    @Test("Billing grace period preserves active access even when expirationDate <= now")
    func billingGracePeriodPreservesAccess() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pastExpiry = now.addingTimeInterval(-3_600)

        let graceSubscription = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.monthly.rawValue,
            isRevoked: false,
            isVerified: true,
            isIntroductoryFreeTrial: false,
            isInBillingGracePeriod: true,
            expirationDate: pastExpiry,
            willAutoRenew: true,
            purchaseDate: now.addingTimeInterval(-31 * 86_400)
        )
        let subStatus = EntitlementResolver.resolve(snapshots: [graceSubscription], now: now)
        #expect(
            subStatus == .activeSubscription(
                productID: VibeArborProductID.monthly.rawValue,
                expirationDate: pastExpiry,
                willAutoRenew: true
            )
        )
        #expect(subStatus.canMutate == true)
        #expect(subStatus.canExecute == true)
        #expect(subStatus.isReadOnly == false)

        let graceTrial = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.yearly.rawValue,
            isRevoked: false,
            isVerified: true,
            isIntroductoryFreeTrial: true,
            isInBillingGracePeriod: true,
            expirationDate: now,
            willAutoRenew: true,
            purchaseDate: now.addingTimeInterval(-14 * 86_400)
        )
        let trialStatus = EntitlementResolver.resolve(snapshots: [graceTrial], now: now)
        #expect(
            trialStatus == .activeTrial(
                productID: VibeArborProductID.yearly.rawValue,
                expirationDate: now,
                willAutoRenew: true
            )
        )
        #expect(trialStatus.canMutate == true)

        // Revoked transactions in grace period must still be denied access
        let revokedGrace = EntitlementTransactionSnapshot(
            productID: VibeArborProductID.monthly.rawValue,
            isRevoked: true,
            isVerified: true,
            isInBillingGracePeriod: true,
            expirationDate: pastExpiry,
            purchaseDate: now.addingTimeInterval(-31 * 86_400)
        )
        #expect(
            EntitlementResolver.resolve(snapshots: [revokedGrace], now: now)
                == .readAndExportOnly(reason: .revoked)
        )
    }

    // MARK: - EntitlementGate Tests

    @MainActor
    @Test("EntitlementGate purchase, restore, error handling, and DEBUG override flow")
    func entitlementGateLifecycle() async {
        let backing = MockStoreKitBacking()
        let gate = EntitlementGate(backing: backing)

        await gate.refreshAll()
        #expect(gate.products.count == 3)
        #expect(gate.status == .readAndExportOnly(reason: .trialNotStarted))
        #expect(gate.isReadOnly == true)

        let expiry = Date().addingTimeInterval(14 * 86_400)
        await backing.state.setNextPurchaseOutcome(
            .purchased,
            resultingSnapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.yearly.rawValue,
                    isVerified: true,
                    isIntroductoryFreeTrial: true,
                    expirationDate: expiry,
                    willAutoRenew: true
                ),
            ]
        )

        let outcome = await gate.purchase(productID: VibeArborProductID.yearly.rawValue)
        #expect(outcome == .purchased)
        #expect(gate.canMutate == true)
        #expect(gate.canExecute == true)
        #expect(gate.lastError == nil)
        #expect(await backing.state.purchaseHistory == [VibeArborProductID.yearly.rawValue])

        // Simulate StoreKit updating intro-offer eligibility after trial consumption; restore refreshes products.
        await backing.state.setProducts([
            EntitlementProductSummary(
                id: VibeArborProductID.yearly.rawValue,
                displayName: "VibeArbor Pro Yearly",
                description: "Annual subscription",
                displayPrice: "99,99 €",
                price: Decimal(string: "99.99")!,
                introTrialLabel: nil,
                isLifetime: false,
                isEligibleForIntroOffer: false
            ),
        ])

        // Restore failure surfaces error cleanly
        await backing.state.setRestoreBehavior(error: MockError.syncFailed)
        await gate.restorePurchases()
        #expect(gate.lastError == MockError.syncFailed.localizedDescription)

        // Restore lifetime clears error and unlocks permanently
        await backing.state.setRestoreBehavior(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.lifetime.rawValue,
                    isVerified: true
                ),
            ],
            error: nil
        )
        await gate.restorePurchases()
        #expect(gate.lastError == nil)
        #expect(gate.status == .lifetimeUnlocked)
        #expect(gate.products.first?.isEligibleForIntroOffer == false)

        #if DEBUG
        gate.setDebugOverrideStatus(.readAndExportOnly(reason: .subscriptionExpired))
        #expect(gate.status == .readAndExportOnly(reason: .subscriptionExpired))
        #expect(gate.isReadOnly == true)

        gate.setDebugOverrideStatus(nil)
        #expect(gate.status == .lifetimeUnlocked)
        #expect(gate.canMutate == true)
        #endif
    }

    @Test("Annual savings percentage computes accurately across valid and edge-case pricing")
    @MainActor
    func annualSavingsPercentageCalculation() async {
        // 9.99 €/mo * 12 = 119.88 €; (119.88 - 99.99) / 119.88 = 16.591...% -> 17%
        #expect(
            EntitlementProductSummary.annualSavingsPercent(
                monthlyPrice: Decimal(string: "9.99")!,
                yearlyPrice: Decimal(string: "99.99")!
            ) == 17
        )
        // 9.99 * 12 = 119.88; (119.88 - 89.99) / 119.88 = 24.933...% -> 25%
        #expect(
            EntitlementProductSummary.annualSavingsPercent(
                monthlyPrice: Decimal(string: "9.99")!,
                yearlyPrice: Decimal(string: "89.99")!
            ) == 25
        )
        // Edge cases returning nil
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: 0, yearlyPrice: 90) == nil)
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: -9, yearlyPrice: 90) == nil)
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: 9, yearlyPrice: 0) == nil)
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: 9, yearlyPrice: -10) == nil)
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: 9, yearlyPrice: 108) == nil)
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: 9, yearlyPrice: 120) == nil)

        let backing = MockStoreKitBacking()
        let gate = EntitlementGate(backing: backing)
        #expect(gate.annualSavingsPercent == nil)
        await gate.refreshAll()
        #expect(gate.annualSavingsPercent == 17)
    }

    @Test("EntitlementProductSummary normalizes isEligibleForIntroOffer across true, false, nil label, and lifetime")
    func introOfferEligibilityNormalization() {
        let eligibleSub = EntitlementProductSummary(
            id: VibeArborProductID.yearly.rawValue,
            displayName: "VibeArbor Pro Yearly",
            description: "Annual",
            displayPrice: "99,99 €",
            price: Decimal(string: "99.99")!,
            introTrialLabel: "14-day free trial",
            isLifetime: false
        )
        #expect(eligibleSub.isEligibleForIntroOffer == true)

        let ineligibleSub = EntitlementProductSummary(
            id: VibeArborProductID.monthly.rawValue,
            displayName: "VibeArbor Pro Monthly",
            description: "Monthly",
            displayPrice: "9,99 €",
            price: Decimal(string: "9.99")!,
            introTrialLabel: "14-day free trial",
            isLifetime: false,
            isEligibleForIntroOffer: false
        )
        #expect(ineligibleSub.isEligibleForIntroOffer == false)

        let nilLabelSub = EntitlementProductSummary(
            id: VibeArborProductID.monthly.rawValue,
            displayName: "VibeArbor Pro Monthly",
            description: "Monthly",
            displayPrice: "9,99 €",
            price: Decimal(string: "9.99")!,
            introTrialLabel: nil,
            isLifetime: false,
            isEligibleForIntroOffer: true
        )
        #expect(nilLabelSub.isEligibleForIntroOffer == false)

        let lifetimeWithTrialFlag = EntitlementProductSummary(
            id: VibeArborProductID.lifetime.rawValue,
            displayName: "VibeArbor Pro Lifetime",
            description: "Lifetime",
            displayPrice: "299,99 €",
            price: Decimal(string: "299.99")!,
            introTrialLabel: "14-day free trial",
            isLifetime: true,
            isEligibleForIntroOffer: true
        )
        #expect(lifetimeWithTrialFlag.isEligibleForIntroOffer == false)
    }

    // MARK: - WorkspaceExporter Tests

    @Test("WorkspaceExporter creates valid ZIP, excludes build/internal dirs, and blocks escaping symlinks")
    func workspaceExporterZIPAndSecurity() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("vibearbor-export-tests-\(UUID().uuidString)", isDirectory: true)
        let workspaceDir = tempRoot.appendingPathComponent("my-repo", isDirectory: true)
        let outputDir = tempRoot.appendingPathComponent("exports", isDirectory: true)
        let outsideSecretFile = tempRoot.appendingPathComponent("outside-secret.txt", isDirectory: false)
        let outsideDir = tempRoot.appendingPathComponent("outside-dir", isDirectory: true)

        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        try "TOP_SECRET_OUTSIDE".write(to: outsideSecretFile, atomically: true, encoding: .utf8)
        try "DIR_SECRET".write(
            to: outsideDir.appendingPathComponent("secret.txt"),
            atomically: true,
            encoding: .utf8
        )

        // Real workspace files
        let srcDir = workspaceDir.appendingPathComponent("src", isDirectory: true)
        let gitDir = workspaceDir.appendingPathComponent(".git", isDirectory: true)
        let gitObjectsDir = gitDir.appendingPathComponent("objects/ab", isDirectory: true)
        let nodeModulesDir = workspaceDir.appendingPathComponent("node_modules/pkg", isDirectory: true)
        let bunDir = workspaceDir.appendingPathComponent(".bun/install/cache", isDirectory: true)
        let dbDir = workspaceDir.appendingPathComponent("db", isDirectory: true)

        for dir in [srcDir, gitObjectsDir, nodeModulesDir, bunDir, dbDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let mainFile = srcDir.appendingPathComponent("index.ts")
        let readmeFile = workspaceDir.appendingPathComponent("README.md")
        let emptyFile = srcDir.appendingPathComponent("empty.txt")
        let gitHeadFile = gitDir.appendingPathComponent("HEAD")

        try "export const hello = 'VibeArbor';\n".write(to: mainFile, atomically: true, encoding: .utf8)
        try "# My Repo\n".write(to: readmeFile, atomically: true, encoding: .utf8)
        try Data().write(to: emptyFile)
        try "ref: refs/heads/main\n".write(to: gitHeadFile, atomically: true, encoding: .utf8)

        // Excluded entries
        try "console.log('excluded');".write(
            to: nodeModulesDir.appendingPathComponent("index.js"),
            atomically: true,
            encoding: .utf8
        )
        try Data([0x01, 0x02, 0x03]).write(to: gitObjectsDir.appendingPathComponent("cdef1234"))
        try "cache".write(to: bunDir.appendingPathComponent("mod.js"), atomically: true, encoding: .utf8)
        try "junk".write(to: workspaceDir.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        try "sqlite".write(to: dbDir.appendingPathComponent("state.sqlite"), atomically: true, encoding: .utf8)

        // Escaping symlinks (file and directory)
        let escapingFileLink = workspaceDir.appendingPathComponent("evil-file-link.txt")
        let escapingDirLink = workspaceDir.appendingPathComponent("evil-dir-link")
        #expect(symlink(outsideSecretFile.path, escapingFileLink.path) == 0)
        #expect(symlink(outsideDir.path, escapingDirLink.path) == 0)

        let exporter = WorkspaceExporter()
        let zipURL = try exporter.exportWorkspaceToZIP(workspaceURL: workspaceDir, outputDirectory: outputDir)
        #expect(fm.fileExists(atPath: zipURL.path))
        #expect(zipURL.pathExtension == "zip")

        let zipData = try Data(contentsOf: zipURL)
        // Verify Local File Header signature PK\x03\x04
        #expect(zipData.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]))
        // Verify EOCD signature PK\x05\x06 at tail (22 bytes, comment length 0)
        #expect(zipData.count >= 22)
        let eocdOffset = zipData.count - 22
        #expect(zipData[eocdOffset..<(eocdOffset + 4)] == Data([0x50, 0x4B, 0x05, 0x06]))

        let entryNames = try parseCentralDirectoryEntryNames(zipData: zipData)
        #expect(entryNames == [".git/HEAD", "README.md", "src/empty.txt", "src/index.ts"])
        #expect(!entryNames.contains(where: { $0.contains("node_modules") }))
        #expect(!entryNames.contains(where: { $0.contains(".git/objects") }))
        #expect(!entryNames.contains(where: { $0.contains(".bun") }))
        #expect(!entryNames.contains(where: { $0.contains(".DS_Store") }))
        #expect(!entryNames.contains(where: { $0.hasPrefix("db/") || $0 == "db" }))
        #expect(!entryNames.contains(where: { $0.contains("evil-") }))

        #if os(macOS)
        let unzipTest = Process()
        unzipTest.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzipTest.arguments = ["-t", zipURL.path]
        let outPipe = Pipe()
        unzipTest.standardOutput = outPipe
        unzipTest.standardError = outPipe
        try unzipTest.run()
        unzipTest.waitUntilExit()
        #expect(unzipTest.terminationStatus == 0)
        #endif
    }

    @Test("WorkspaceExporter enforces byte and file count safety caps")
    func workspaceExporterEnforcesCaps() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("vibearbor-export-caps-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        try Data(repeating: 0x41, count: 64).write(to: tempRoot.appendingPathComponent("a.bin"))
        try Data(repeating: 0x42, count: 64).write(to: tempRoot.appendingPathComponent("b.bin"))

        let smallSizeExporter = WorkspaceExporter(maxTotalBytes: 100, maxFileCount: 10)
        #expect(throws: WorkspaceExporterError.sizeLimitExceeded(maxBytes: 100)) {
            _ = try smallSizeExporter.exportWorkspaceToZIP(workspaceURL: tempRoot)
        }

        let smallCountExporter = WorkspaceExporter(maxTotalBytes: 10_000, maxFileCount: 1)
        #expect(throws: WorkspaceExporterError.fileCountLimitExceeded(maxFiles: 1)) {
            _ = try smallCountExporter.exportWorkspaceToZIP(workspaceURL: tempRoot)
        }
    }

    // MARK: - Pure Swift ZIP Central Directory Inspector

    private func parseCentralDirectoryEntryNames(zipData: Data) throws -> [String] {
        let eocdOffset = zipData.count - 22
        let recordCount = Int(readUInt16LE(zipData, at: eocdOffset + 10))
        var cursor = Int(readUInt32LE(zipData, at: eocdOffset + 16))
        var names: [String] = []

        for _ in 0..<recordCount {
            let signature = readUInt32LE(zipData, at: cursor)
            #expect(signature == 0x0201_4B50)
            let nameLen = Int(readUInt16LE(zipData, at: cursor + 28))
            let extraLen = Int(readUInt16LE(zipData, at: cursor + 30))
            let commentLen = Int(readUInt16LE(zipData, at: cursor + 32))
            let nameStart = cursor + 46
            let nameData = zipData[nameStart..<(nameStart + nameLen)]
            if let name = String(data: nameData, encoding: .utf8) {
                names.append(name)
            }
            cursor = nameStart + nameLen + extraLen + commentLen
        }
        return names
    }

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
