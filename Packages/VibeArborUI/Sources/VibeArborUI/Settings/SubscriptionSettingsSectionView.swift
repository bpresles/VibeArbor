import Foundation
#if canImport(StoreKit)
import StoreKit
#endif
import SwiftUI
import VibeArborContracts
import VibeArborCore

#if os(iOS)
import UIKit
#endif

/// VibeArbor Pro subscription status, StoreKit 2 plan management, restore purchases, and offer code redemption.
public struct SubscriptionSettingsSectionView: View {
    private let entitlementGate: EntitlementGate?
    private let onOpenPaywall: (@MainActor () -> Void)?

    @State private var statusBanner: String?
    @State private var isShowingOfferCodeRedemption = false

    public init(
        entitlementGate: EntitlementGate? = nil,
        onOpenPaywall: (@MainActor () -> Void)? = nil
    ) {
        self.entitlementGate = entitlementGate
        self.onOpenPaywall = onOpenPaywall
    }

    public var body: some View {
        Form {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "info.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }

            if let error = entitlementGate?.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            statusCardSection
            actionsSection

            #if DEBUG
            debugOverridesSection
            #endif
        }
        .navigationTitle("VibeArbor Pro")
        .applySubscriptionOfferCodeRedemption(isPresented: $isShowingOfferCodeRedemption) { result in
            handleOfferCodeRedemptionResult(result)
        }
    }

    // MARK: - Status Card

    private var statusCardSection: some View {
        Section {
            if let entitlementGate {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(entitlementGate.status.badgeText, systemImage: statusIcon(for: entitlementGate.status))
                            .font(.headline)
                            .foregroundStyle(statusTint(for: entitlementGate.status))
                        Spacer()
                        Text(entitlementGate.isReadOnly ? "Read-Only" : "Active")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(statusTint(for: entitlementGate.status).opacity(0.16), in: Capsule())
                            .foregroundStyle(statusTint(for: entitlementGate.status))
                    }

                    Text(statusDetailText(for: entitlementGate.status))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                Text("StoreKit entitlement service is not connected in this preview.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Subscription Status")
        }
    }

    // MARK: - Actions

    private var actionsSection: some View {
        Section {
            Button {
                Task { await handleUpgradeOrManage() }
            } label: {
                Label(upgradeButtonTitle, systemImage: "crown.fill")
            }
            .disabled(entitlementGate?.isLoading == true)

            Button {
                Task { await restorePurchases() }
            } label: {
                HStack {
                    Label("Restore Purchases", systemImage: "arrow.clockwise.circle")
                    if entitlementGate?.isLoading == true {
                        Spacer()
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(entitlementGate == nil || entitlementGate?.isLoading == true)

            #if os(iOS) && canImport(StoreKit)
            Button {
                statusBanner = nil
                isShowingOfferCodeRedemption = true
            } label: {
                Label("Redeem Offer / Promo Code", systemImage: "ticket")
            }
            .disabled(entitlementGate?.isLoading == true)
            #endif
        } header: {
            Text("Manage Plan")
        }
    }

    // MARK: - DEBUG Overrides

    #if DEBUG
    private var debugOverridesSection: some View {
        Section {
            if let entitlementGate {
                Button("Simulate Lifetime Unlocked") {
                    entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
                }
                Button("Simulate 14-Day Trial") {
                    entitlementGate.setDebugOverrideStatus(
                        .activeTrial(
                            productID: VibeArborProductID.yearly.rawValue,
                            expirationDate: Date().addingTimeInterval(14 * 86_400),
                            willAutoRenew: true
                        )
                    )
                }
                Button("Simulate Read & Export Only") {
                    entitlementGate.setDebugOverrideStatus(
                        .readAndExportOnly(reason: .subscriptionExpired)
                    )
                }
                Button("Use Live StoreKit") {
                    entitlementGate.setDebugOverrideStatus(nil)
                }
            } else {
                Text("EntitlementGate not provided.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Debug Entitlement Overrides")
        } footer: {
            Text("Available in DEBUG builds only. Stripped automatically from Release builds.")
        }
    }
    #endif

    // MARK: - Helpers

    private var upgradeButtonTitle: String {
        guard let status = entitlementGate?.status else {
            return "Upgrade / Change Plan"
        }
        switch status {
        case .activeTrial, .activeSubscription:
            return "Manage Subscription"
        case .lifetimeUnlocked:
            return "View Plans"
        case .readAndExportOnly:
            return "Upgrade / Change Plan"
        }
    }

    private func handleUpgradeOrManage() async {
        statusBanner = nil
        #if os(iOS) && canImport(StoreKit)
        if let status = entitlementGate?.status {
            switch status {
            case .activeTrial, .activeSubscription:
                if let windowScene = activeWindowScene() {
                    do {
                        try await AppStore.showManageSubscriptions(in: windowScene)
                        await entitlementGate?.refreshEntitlements()
                        return
                    } catch {
                        statusBanner = error.localizedDescription
                        return
                    }
                }
            case .lifetimeUnlocked, .readAndExportOnly:
                break
            }
        }
        #endif
        onOpenPaywall?()
    }

    private func restorePurchases() async {
        guard let entitlementGate else { return }
        statusBanner = nil
        await entitlementGate.restorePurchases()
        if !entitlementGate.isReadOnly {
            statusBanner = "VibeArbor Pro entitlement restored (\(entitlementGate.status.badgeText))."
        } else if entitlementGate.lastError == nil {
            statusBanner = "No active Pro purchases or trials were found for this Apple Account."
        }
    }

    private func handleOfferCodeRedemptionResult(_ result: Result<Void, Error>) {
        switch result {
        case .success:
            statusBanner = "Offer code redeemed. Refreshing VibeArbor Pro entitlements…"
            Task {
                await entitlementGate?.refreshAll()
                if let gate = entitlementGate, !gate.isReadOnly {
                    statusBanner = "Offer code redeemed (\(gate.status.badgeText))."
                }
            }
        case let .failure(error):
            if isUserCancelledError(error) {
                statusBanner = "Offer code redemption was cancelled."
            } else {
                statusBanner = "Could not redeem offer code: \(error.localizedDescription)"
            }
        }
    }

    private func isUserCancelledError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        #if canImport(StoreKit)
        if case .userCancelled = error as? StoreKitError {
            return true
        }
        #endif
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
    }

    #if os(iOS)
    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }
    #endif

    private func statusIcon(for status: EntitlementStatus) -> String {
        switch status {
        case .activeTrial, .activeSubscription:
            return "crown.fill"
        case .lifetimeUnlocked:
            return "checkmark.seal.fill"
        case .readAndExportOnly:
            return "lock.open"
        }
    }

    private func statusTint(for status: EntitlementStatus) -> Color {
        switch status {
        case .activeTrial, .activeSubscription, .lifetimeUnlocked:
            return .yellow
        case .readAndExportOnly:
            return .orange
        }
    }

    private func statusDetailText(for status: EntitlementStatus) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none

        switch status {
        case let .activeTrial(productID, expirationDate, willAutoRenew):
            let renewText = willAutoRenew ? "Auto-renews" : "Cancelled (active until)"
            return "\(planName(for: productID)) · \(renewText) \(formatter.string(from: expirationDate))."
        case let .activeSubscription(productID, expirationDate, willAutoRenew):
            let renewText = willAutoRenew ? "Renews" : "Expires"
            return "\(planName(for: productID)) · \(renewText) \(formatter.string(from: expirationDate))."
        case .lifetimeUnlocked:
            return "Perpetual VibeArbor Pro unlock. All local IDE, runtime, and agent features enabled."
        case let .readAndExportOnly(reason):
            switch reason {
            case .trialNotStarted:
                return "Read & Export Only mode. Start your 14-day free trial or unlock Lifetime to edit and run."
            case .subscriptionExpired:
                return "Subscription expired. Your files remain browsable and exportable in Read & Export Only mode."
            case .revoked:
                return "Entitlement was revoked. Restore purchases or select a plan to re-enable editing."
            case .unverified:
                return "StoreKit transaction could not be verified. Restore purchases to refresh access."
            }
        }
    }

    private func planName(for productID: String) -> String {
        switch productID {
        case VibeArborProductID.monthly.rawValue:
            return "Pro Monthly"
        case VibeArborProductID.yearly.rawValue:
            return "Pro Yearly"
        case VibeArborProductID.lifetime.rawValue:
            return "Pro Lifetime"
        default:
            return productID
        }
    }
}

// MARK: - StoreKit Offer Code Redemption Modifier

private extension View {
    @ViewBuilder
    func applySubscriptionOfferCodeRedemption(
        isPresented: Binding<Bool>,
        onResult: @escaping @MainActor (Result<Void, Error>) -> Void
    ) -> some View {
        #if os(iOS) && canImport(StoreKit)
        modifier(SubscriptionOfferCodeRedemptionModifier(isPresented: isPresented, onResult: onResult))
        #else
        self
        #endif
    }
}

#if os(iOS) && canImport(StoreKit)
private struct SubscriptionOfferCodeRedemptionModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onResult: @MainActor (Result<Void, Error>) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            content.offerCodeRedemption(options: [], isPresented: $isPresented) { result in
                onResult(result.map { _ in () })
            }
        } else {
            content.offerCodeRedemption(isPresented: $isPresented) { result in
                onResult(result)
            }
        }
    }
}
#endif
