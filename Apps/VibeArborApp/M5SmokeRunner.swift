#if DEBUG
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore
import VibeArborUI

/// Context passed from `RootIDEView` into `M5SmokeRunner` for automated `--auto-m5-smoke` verification.
@MainActor
struct M5SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let internalCLIRouter: InternalCLIRouter?
    let commandPaletteItems: [CommandPaletteItem]
    let getWorkspaceLayout: @MainActor () -> WorkspaceLayoutState
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M5 Simulator smoke verification suite (`--auto-m5-smoke`).
enum M5SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m5-smoke")

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    @MainActor
    static func runIfRequested(context: M5SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m5-smoke") else {
            return
        }

        logger.notice("Starting --auto-m5-smoke verification…")
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            try verifyPrivacyManifest()
            try verifyInfoPlistCompliance()
            try verifyCommandPaletteFilter(items: context.commandPaletteItems)
            try await verifyBrowserOpenSplitPaneMount(context: context, layout: layout)
            try verifyEntitlementResolverEdgeCaseMatrix()

            context.setSelectedSection(.browser)
            context.setActiveSmokeStatus("M5_SMOKE_ALL_PASS")
            logger.notice("M5_SMOKE_ALL_PASS")
        } catch {
            let message = "M5_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - 1. PrivacyInfo.xcprivacy Verification

    private static func verifyPrivacyManifest() throws {
        guard let privacyURL = Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy") else {
            throw SmokeError.failed("PrivacyInfo.xcprivacy missing from Bundle.main")
        }

        let data = try Data(contentsOf: privacyURL)
        let plistObject = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let plist = plistObject as? [String: Any] else {
            throw SmokeError.failed("PrivacyInfo.xcprivacy did not decode as a property list dictionary")
        }

        guard let tracking = plist["NSPrivacyTracking"] as? Bool, tracking == false else {
            throw SmokeError.failed("PrivacyInfo.xcprivacy NSPrivacyTracking must be false")
        }

        guard let collectedDataTypes = plist["NSPrivacyCollectedDataTypes"] as? [Any],
              collectedDataTypes.isEmpty
        else {
            throw SmokeError.failed("PrivacyInfo.xcprivacy NSPrivacyCollectedDataTypes must be empty")
        }

        guard let accessedAPITypes = plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]] else {
            throw SmokeError.failed("PrivacyInfo.xcprivacy NSPrivacyAccessedAPITypes missing or invalid")
        }

        let declaredTypes = Set(accessedAPITypes.compactMap { $0["NSPrivacyAccessedAPIType"] as? String })
        let requiredCategories = [
            "FileTimestamp",
            "SystemBootTime",
            "DiskSpace",
            "UserDefaults",
        ]
        for category in requiredCategories {
            let fullKey = "NSPrivacyAccessedAPICategory\(category)"
            let hasCategory = declaredTypes.contains {
                $0 == fullKey || $0 == category || $0.localizedCaseInsensitiveContains(category)
            }
            guard hasCategory else {
                throw SmokeError.failed("PrivacyInfo.xcprivacy missing required API category: \(fullKey)")
            }
        }

        logger.notice("Check 1/5 OK: PrivacyInfo.xcprivacy verified")
    }

    // MARK: - 2. Bundle Info.plist App Store Compliance

    private static func verifyInfoPlistCompliance() throws {
        guard let info = Bundle.main.infoDictionary else {
            throw SmokeError.failed("Bundle.main.infoDictionary is unavailable")
        }

        guard let nonExemptEncryption = info["ITSAppUsesNonExemptEncryption"] as? Bool,
              nonExemptEncryption == false
        else {
            throw SmokeError.failed("Info.plist ITSAppUsesNonExemptEncryption must be false")
        }

        guard let supportsMultipleScenes = info["UIApplicationSupportsMultipleScenes"] as? Bool,
              supportsMultipleScenes == true
        else {
            throw SmokeError.failed("Info.plist UIApplicationSupportsMultipleScenes must be true")
        }

        guard let supportsLiveActivities = info["NSSupportsLiveActivities"] as? Bool,
              supportsLiveActivities == true
        else {
            throw SmokeError.failed("Info.plist NSSupportsLiveActivities must be true")
        }

        let hasM1Capability: Bool = {
            if let caps = info["UIRequiredDeviceCapabilities"] as? [String] {
                return caps.contains("ipad-minimum-performance-m1")
            }
            if let capsDict = info["UIRequiredDeviceCapabilities"] as? [String: Bool] {
                return capsDict["ipad-minimum-performance-m1"] == true
            }
            return false
        }()
        guard hasM1Capability else {
            throw SmokeError.failed("Info.plist UIRequiredDeviceCapabilities missing 'ipad-minimum-performance-m1'")
        }

        logger.notice("Check 2/5 OK: Info.plist compliance flags verified")
    }

    // MARK: - 3. CommandPaletteView.filter

    @MainActor
    private static func verifyCommandPaletteFilter(items: [CommandPaletteItem]) throws {
        guard !items.isEmpty else {
            throw SmokeError.failed("CommandPalette items must not be empty")
        }

        let allItems = CommandPaletteView.filter(items: items, query: "")
        guard allItems.count == items.count else {
            throw SmokeError.failed("Empty query should return all \(items.count) items, got \(allItems.count)")
        }

        let sectionMatches = CommandPaletteView.filter(items: items, query: "Browser")
        guard sectionMatches.contains(where: { $0.id == "section.browser" }) else {
            throw SmokeError.failed("CommandPaletteView.filter failed to match 'Browser' section")
        }

        let actionMatches = CommandPaletteView.filter(items: items, query: "Split Right")
        let shortcutMatches = CommandPaletteView.filter(items: items, query: "⌘D")
        guard actionMatches.contains(where: { $0.id == "workspace.splitRight" }),
              shortcutMatches.contains(where: { $0.id == "workspace.splitRight" })
        else {
            throw SmokeError.failed("CommandPaletteView.filter failed to match 'Split Right' / '⌘D'")
        }

        let emptyMatches = CommandPaletteView.filter(items: items, query: "zz-nonexistent-m5-command-999")
        guard emptyMatches.isEmpty else {
            throw SmokeError.failed("Non-matching CommandPalette query expected 0 items, got \(emptyMatches.count)")
        }

        logger.notice("Check 3/5 OK: CommandPaletteView.filter verified")
    }

    // MARK: - 4. varbor browser open Split-Pane Mount & Security Rejection

    @MainActor
    private static func verifyBrowserOpenSplitPaneMount(
        context: M5SmokeContext,
        layout: AppGroupContainer.LayoutURLs
    ) async throws {
        guard let router = context.internalCLIRouter else {
            throw SmokeError.failed("InternalCLIRouter was not initialized")
        }

        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        let beforePaneIDs = Set(
            SplitPaneTreeEngine.allPanes(in: context.getWorkspaceLayout())
                .filter { $0.kind == .browser }
                .map(\.id)
        )

        let cwd = layout.repos.path
        let openResult = await router.execute(
            argv: ["varbor", "browser", "open", "http://127.0.0.1:3000", "--lan"],
            cwd: cwd
        )
        guard openResult.exitCode == 0 else {
            throw SmokeError.failed(
                "varbor browser open http://127.0.0.1:3000 --lan failed (exit=\(openResult.exitCode)): \(openResult.stderr)"
            )
        }

        // Parse the printed paneID from stdout: "Opened browser pane <UUID> -> ..."
        let printedUUID: UUID? = {
            let tokens = openResult.stdout.components(separatedBy: .whitespacesAndNewlines)
            return tokens.compactMap { UUID(uuidString: $0) }.first
        }()
        guard let returnedPaneID = printedUUID else {
            throw SmokeError.failed("varbor browser open did not print a valid pane UUID: \(openResult.stdout)")
        }

        let currentLayout = context.getWorkspaceLayout()
        let mountedBrowserPanes = SplitPaneTreeEngine.allPanes(in: currentLayout).filter { pane in
            pane.kind == .browser
                && !beforePaneIDs.contains(pane.id)
                && (pane.urlString?.contains("127.0.0.1:3000") == true)
        }
        guard currentLayout.sidebar.open,
              let mountedPane = mountedBrowserPanes.first(where: { $0.id == returnedPaneID }),
              mountedPane.allowLAN == true
        else {
            throw SmokeError.failed(
                "varbor browser open paneID (\(returnedPaneID.uuidString)) did not match mounted .browser pane with allowLAN=true"
            )
        }

        let listResult = await router.execute(argv: ["varbor", "browser", "list"], cwd: cwd)
        let idOccurrences = listResult.stdout.components(separatedBy: returnedPaneID.uuidString).count - 1
        guard listResult.exitCode == 0, idOccurrences == 1 else {
            throw SmokeError.failed(
                "Expected returned paneID exactly once in 'varbor browser list', got count=\(idOccurrences) output=\(listResult.stdout)"
            )
        }

        let blockedResult = await router.execute(
            argv: ["varbor", "browser", "open", "file:///etc/passwd"],
            cwd: cwd
        )
        let blockedOutput = blockedResult.stderr + blockedResult.stdout
        guard blockedResult.exitCode != 0,
              blockedOutput.localizedCaseInsensitiveContains("disallowed")
        else {
            throw SmokeError.failed(
                "Expected file:///etc/passwd to be rejected cleanly, got exit=\(blockedResult.exitCode) output=\(blockedOutput)"
            )
        }

        let leakedFilePanes = SplitPaneTreeEngine.allPanes(in: context.getWorkspaceLayout()).filter {
            $0.urlString?.contains("/etc/passwd") == true
        }
        guard leakedFilePanes.isEmpty else {
            throw SmokeError.failed("Rejected file:///etc/passwd URL leaked into workspaceLayout")
        }

        logger.notice("Check 4/5 OK: varbor browser open split-pane mount & file:// rejection verified")
    }

    // MARK: - 5. StoreKit 2 EntitlementResolver Edge-Case Matrix

    private static func verifyEntitlementResolverEdgeCaseMatrix() throws {
        let now = Date(timeIntervalSince1970: 1_760_300_000)

        // 1. Fresh install -> .trialNotStarted
        let fresh = EntitlementResolver.resolve(snapshots: [], now: now)
        guard fresh == .readAndExportOnly(reason: .trialNotStarted),
              !fresh.canMutate,
              !fresh.canExecute,
              fresh.isReadOnly
        else {
            throw SmokeError.failed("Fresh install did not resolve to .readAndExportOnly(.trialNotStarted)")
        }

        // 2. 14-day active trial
        let trialExpiry = now.addingTimeInterval(14 * 86_400)
        let activeTrial = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.yearly.rawValue,
                    isRevoked: false,
                    isVerified: true,
                    isIntroductoryFreeTrial: true,
                    expirationDate: trialExpiry,
                    willAutoRenew: true,
                    purchaseDate: now
                ),
            ],
            now: now
        )
        guard activeTrial == .activeTrial(
            productID: VibeArborProductID.yearly.rawValue,
            expirationDate: trialExpiry,
            willAutoRenew: true
        ), activeTrial.canMutate, activeTrial.canExecute, !activeTrial.isReadOnly else {
            throw SmokeError.failed("14-day trial did not resolve to .activeTrial with full access")
        }

        // 3. Early-cancelled trial (willAutoRenew == false) retains full access until expiration
        let cancelledTrialExpiry = now.addingTimeInterval(10 * 86_400)
        let earlyCancelledTrial = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.monthly.rawValue,
                    isRevoked: false,
                    isVerified: true,
                    isIntroductoryFreeTrial: true,
                    expirationDate: cancelledTrialExpiry,
                    willAutoRenew: false,
                    purchaseDate: now.addingTimeInterval(-4 * 86_400)
                ),
            ],
            now: now
        )
        guard earlyCancelledTrial == .activeTrial(
            productID: VibeArborProductID.monthly.rawValue,
            expirationDate: cancelledTrialExpiry,
            willAutoRenew: false
        ), earlyCancelledTrial.canMutate, earlyCancelledTrial.canExecute, !earlyCancelledTrial.isReadOnly else {
            throw SmokeError.failed("Early-cancelled trial did not retain .activeTrial full access")
        }

        // 4. Billing grace period preserves active access past expirationDate
        let pastGraceExpiry = now.addingTimeInterval(-3_600)
        let graceStatus = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.monthly.rawValue,
                    isRevoked: false,
                    isVerified: true,
                    isIntroductoryFreeTrial: false,
                    isInBillingGracePeriod: true,
                    expirationDate: pastGraceExpiry,
                    willAutoRenew: true,
                    purchaseDate: now.addingTimeInterval(-31 * 86_400)
                ),
            ],
            now: now
        )
        guard graceStatus == .activeSubscription(
            productID: VibeArborProductID.monthly.rawValue,
            expirationDate: pastGraceExpiry,
            willAutoRenew: true
        ), graceStatus.canMutate, graceStatus.canExecute, !graceStatus.isReadOnly else {
            throw SmokeError.failed("Billing grace period did not preserve active subscription access")
        }

        // 5. Expired trial/subscription -> .subscriptionExpired
        let expired = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.yearly.rawValue,
                    isRevoked: false,
                    isVerified: true,
                    isIntroductoryFreeTrial: true,
                    expirationDate: now.addingTimeInterval(-1),
                    willAutoRenew: false,
                    purchaseDate: now.addingTimeInterval(-14 * 86_400)
                ),
            ],
            now: now
        )
        guard expired == .readAndExportOnly(reason: .subscriptionExpired),
              !expired.canMutate,
              !expired.canExecute,
              expired.isReadOnly
        else {
            throw SmokeError.failed("Expired subscription did not resolve to .readAndExportOnly(.subscriptionExpired)")
        }

        // 6. Lifetime -> .lifetimeUnlocked
        let lifetime = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.lifetime.rawValue,
                    isRevoked: false,
                    isVerified: true,
                    purchaseDate: now
                ),
            ],
            now: now
        )
        guard lifetime == .lifetimeUnlocked,
              lifetime.canMutate,
              lifetime.canExecute,
              !lifetime.isReadOnly
        else {
            throw SmokeError.failed("Lifetime snapshot did not resolve to .lifetimeUnlocked")
        }

        // 7. Revoked -> .revoked
        let revoked = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.lifetime.rawValue,
                    isRevoked: true,
                    isVerified: true,
                    purchaseDate: now
                ),
            ],
            now: now
        )
        guard revoked == .readAndExportOnly(reason: .revoked),
              !revoked.canMutate,
              !revoked.canExecute,
              revoked.isReadOnly
        else {
            throw SmokeError.failed("Revoked snapshot did not resolve to .readAndExportOnly(.revoked)")
        }

        logger.notice("Check 5/5 OK: StoreKit 2 EntitlementResolver edge-case matrix verified")
    }
}
#endif
