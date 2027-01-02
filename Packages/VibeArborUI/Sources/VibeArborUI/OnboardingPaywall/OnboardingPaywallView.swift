import Foundation
#if canImport(StoreKit)
import StoreKit
#endif
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import VibeArborContracts
import VibeArborCore

/// StoreKit 2 onboarding and upgrade paywall compliant with App Store Guideline 3.1.2c.
public struct OnboardingPaywallView: View {
    private struct PlanDescriptor {
        let productID: VibeArborProductID
        let title: String
        let subtitle: String
        let badge: String?
        let periodSuffix: String
        let periodWord: String
        let isOneTimePurchase: Bool
    }

    @State private var selectedProductID: VibeArborProductID = .yearly
    @State private var statusMessage: String?
    @State private var isShowingOfferCodeRedemption = false

    private let entitlementGate: EntitlementGate
    private let onContinueReadOnly: () -> Void
    private let onUnlocked: () -> Void

    private static let capabilities: [(icon: String, title: String, detail: String)] = [
        ("arrow.triangle.branch", "Native Git, Worktrees & History", "Parallel worktrees, multi-branch graph, rebase & pull --rebase, SSH/HTTPS, and unified diffs."),
        ("chevron.left.forwardslash.chevron.right", "Code Editor & Symbol Outline", "File tree, collapsible Symbol Outline, syntax highlighting, find/replace, and live +N/−M Changes."),
        ("terminal", "POSIX Terminal & Built-in Pagers", "Persistent split terminals, less/more pagers, package.json script runner, and hardware keyboard shortcuts."),
        ("bolt.horizontal.circle", "Full Local JS/TS Toolchain", "Bun & Node.js 26 LTS, npm/pnpm, Rolldown builds, Vitest/Jest tests, Biome, ESLint & Prettier."),
        ("globe", "Live Browser & Mini-DevTools", "Multi-project Vite/Tailwind previews with automatic ports, HMR, console, network & viewports."),
        ("sparkles", "Optional AI Vibecoding (Oh My Pi, BYOK)", "Open anytime with your own API keys or LAN servers, approval modes, custom agents, web skills & /stats."),
    ]

    private static let planDescriptors: [PlanDescriptor] = [
        PlanDescriptor(
            productID: .yearly,
            title: "VibeArbor Pro Yearly",
            subtitle: "Billed annually",
            badge: nil,
            periodSuffix: "/yr",
            periodWord: "year",
            isOneTimePurchase: false
        ),
        PlanDescriptor(
            productID: .monthly,
            title: "VibeArbor Pro Monthly",
            subtitle: "Billed monthly",
            badge: nil,
            periodSuffix: "/mo",
            periodWord: "month",
            isOneTimePurchase: false
        ),
        PlanDescriptor(
            productID: .lifetime,
            title: "VibeArbor Pro Lifetime",
            subtitle: "One-time purchase · No subscription",
            badge: "One-Time",
            periodSuffix: "",
            periodWord: "",
            isOneTimePurchase: true
        ),
    ]

    public init(
        entitlementGate: EntitlementGate,
        onContinueReadOnly: @escaping () -> Void = {},
        onUnlocked: @escaping () -> Void = {}
    ) {
        self.entitlementGate = entitlementGate
        self.onContinueReadOnly = onContinueReadOnly
        self.onUnlocked = onUnlocked
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    headerSection
                    capabilitiesSection
                    planSelectionSection
                    disclosureSection
                    feedbackSection
                    actionsSection
                    legalFooterSection
                }
                .padding(24)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("VibeArbor Pro")
            .accessibilityIdentifier(VibeArborAccessibilityID.Paywall.scrollView)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task {
                await entitlementGate.refreshAll()
            }
            .applyOfferCodeRedemption(isPresented: $isShowingOfferCodeRedemption) { result in
                handleOfferCodeRedemptionResult(result)
            }
        }
    }

    // MARK: - Sections

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                paywallAppIcon

                VStack(alignment: .leading, spacing: 4) {
                    Text("VibeArbor Pro")
                        .font(.largeTitle.bold())
                    Text("Advanced local-first iPad IDE for JS/TS, Git, Terminal & optional BYOK AI.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var paywallAppIcon: some View {
        #if canImport(UIKit)
        if let iconImage = Self.loadUIKitAppIcon() {
            styledAppIconImage(Image(uiImage: iconImage))
        } else {
            paywallFallbackIcon
        }
        #elseif canImport(AppKit)
        if let iconImage = Self.loadAppKitAppIcon() {
            styledAppIconImage(Image(nsImage: iconImage))
        } else {
            paywallFallbackIcon
        }
        #else
        paywallFallbackIcon
        #endif
    }

    private func styledAppIconImage(_ image: Image) -> some View {
        image
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .accessibilityHidden(true)
    }

    private var paywallFallbackIcon: some View {
        Image(systemName: "arrow.triangle.branch")
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(.tint)
            .frame(width: 56, height: 56)
            .background(
                Color.accentColor.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .accessibilityHidden(true)
    }

    #if canImport(UIKit)
    private static func loadUIKitAppIcon() -> UIImage? {
        if let namedIcon = UIImage(named: "VibeArborIcon", in: .main, compatibleWith: nil) {
            return namedIcon
        }
        if let iconsDict = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primaryIcon = iconsDict["CFBundlePrimaryIcon"] as? [String: Any]
        {
            if let iconName = primaryIcon["CFBundleIconName"] as? String,
               let icon = UIImage(named: iconName, in: .main, compatibleWith: nil)
            {
                return icon
            }
            if let iconFiles = primaryIcon["CFBundleIconFiles"] as? [String] {
                for fileName in iconFiles.reversed() {
                    if let icon = UIImage(named: fileName, in: .main, compatibleWith: nil) {
                        return icon
                    }
                }
            }
        }
        return nil
    }
    #elseif canImport(AppKit)
    @MainActor
    private static func loadAppKitAppIcon() -> NSImage? {
        if let namedIcon = NSImage(named: "VibeArborIcon") {
            return namedIcon
        }
        return NSApplication.shared.applicationIconImage
    }
    #endif

    private var capabilitiesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Everything Included")
                .font(.headline)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(Self.capabilities, id: \.title) { item in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: item.icon)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.tint)
                            .frame(width: 24, alignment: .center)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var planSelectionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose Your Plan")
                .font(.headline)

            VStack(spacing: 10) {
                ForEach(Self.planDescriptors, id: \.productID) { descriptor in
                    planCard(for: descriptor)
                }
            }
        }
    }

    private func planCard(for descriptor: PlanDescriptor) -> some View {
        let storeProduct = entitlementGate.products.first { $0.id == descriptor.productID.rawValue }
        let isSelected = selectedProductID == descriptor.productID
        let savingsPercent = descriptor.productID == .yearly ? entitlementGate.annualSavingsPercent : nil

        let title = storeProduct?.displayName ?? descriptor.title
        let badge: String? = {
            if descriptor.isOneTimePurchase {
                return "One-Time"
            }
            if descriptor.productID == .yearly {
                if let savingsPercent {
                    return "Save \(savingsPercent)%"
                }
                return "Best Value"
            }
            return descriptor.badge
        }()
        let subtitle: String = {
            if descriptor.isOneTimePurchase {
                return "One-time purchase · No subscription"
            }
            let baseText: String
            if let storeProduct {
                if isTrialEligible(for: storeProduct), let trialLabel = storeProduct.introTrialLabel {
                    baseText = trialLabel
                } else {
                    baseText = descriptor.productID == .yearly ? "Billed annually" : "Billed monthly"
                }
            } else {
                baseText = descriptor.subtitle
            }
            if descriptor.productID == .yearly, let savingsPercent {
                return "\(baseText) · Save \(savingsPercent)% vs. monthly"
            }
            return baseText
        }()
        let priceLabel: String = {
            if let storeProduct {
                return descriptor.isOneTimePurchase
                    ? storeProduct.displayPrice
                    : (storeProduct.displayPrice + descriptor.periodSuffix)
            }
            return entitlementGate.isLoading ? "Loading…" : "Price unavailable"
        }()

        return Button {
            selectedProductID = descriptor.productID
            statusMessage = nil
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)

                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(
                                    descriptor.productID == .yearly
                                        ? Color.accentColor.opacity(0.18)
                                        : Color.secondary.opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(descriptor.productID == .yearly ? Color.accentColor : Color.secondary)
                        }
                    }

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let storeProduct {
                    Text(
                        descriptor.isOneTimePurchase
                            ? storeProduct.displayPrice
                            : (storeProduct.displayPrice + descriptor.periodSuffix)
                    )
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.primary)
                } else if entitlementGate.isLoading {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Price unavailable")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isSelected ? Color.accentColor.opacity(0.09) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.secondary.opacity(0.22),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(planAccessibilityLabel(title: title, priceText: priceLabel, subtitle: subtitle, badge: badge, isSelected: isSelected))
        .accessibilityHint("Double-tap to select \(title)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var disclosureSection: some View {
        Text(disclosureText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var feedbackSection: some View {
        if let error = entitlementGate.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        } else if let statusMessage {
            Label(statusMessage, systemImage: "info.circle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var actionsSection: some View {
        VStack(spacing: 12) {
            Button {
                Task {
                    await purchaseSelectedPlan()
                }
            } label: {
                HStack(spacing: 8) {
                    if entitlementGate.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(primaryCTATitle)
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(entitlementGate.isLoading || selectedProduct == nil)
            .accessibilityLabel("\(primaryCTATitle) for \(selectedDescriptor.title)")
            .accessibilityHint(
                selectedProduct == nil
                    ? "StoreKit products are unavailable offline"
                    : "Initiates App Store purchase for \(selectedDescriptor.title)"
            )

            if !entitlementGate.isLoading && selectedProduct == nil {
                VStack(spacing: 8) {
                    Text("StoreKit products unavailable offline — retry or continue in Read & Export Only mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        Task {
                            await entitlementGate.refreshAll()
                        }
                    } label: {
                        Label("Retry Loading Plans", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Retry Loading Plans")
                    .accessibilityHint("Reloads StoreKit subscription plans")
                }
            }

            #if os(iOS) && canImport(StoreKit)
            Text("Have a promo or offer code? Redeem it below.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
            #endif

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    restorePurchasesButton
                    redeemOfferCodeButton
                    continueReadOnlyButton
                }
                .frame(maxWidth: .infinity, alignment: .center)

                VStack(alignment: .center, spacing: 10) {
                    HStack(spacing: 12) {
                        restorePurchasesButton
                        redeemOfferCodeButton
                    }
                    continueReadOnlyButton
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private var restorePurchasesButton: some View {
        Button("Restore Purchases") {
            Task {
                await restorePurchases()
            }
        }
        .buttonStyle(.bordered)
        .disabled(entitlementGate.isLoading)
        .accessibilityLabel("Restore Purchases")
        .accessibilityHint("Checks your Apple Account for existing VibeArbor Pro purchases or trials")
    }

    @ViewBuilder
    private var redeemOfferCodeButton: some View {
        #if os(iOS) && canImport(StoreKit)
        Button("Redeem Offer / Promo Code") {
            statusMessage = nil
            isShowingOfferCodeRedemption = true
        }
        .buttonStyle(.bordered)
        .disabled(entitlementGate.isLoading)
        .accessibilityLabel("Redeem Offer or Promo Code")
        .accessibilityHint("Opens App Store offer and promo code redemption")
        #endif
    }

    private var continueReadOnlyButton: some View {
        Button("Continue in Read & Export Only Mode") {
            onContinueReadOnly()
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Continue in Read and Export Only Mode")
        .accessibilityHint("Dismisses the paywall without subscribing; browsing and exporting remain available")
        .accessibilityIdentifier(VibeArborAccessibilityID.Paywall.continueReadOnlyButton)
    }

    private var legalFooterSection: some View {
        HStack(spacing: 12) {
            Link("Terms of Use", destination: URL(string: "https://vibearbor-legal.vercel.app/terms-of-service.html")!)
                .font(.caption)

            Text("•")
                .font(.caption)
                .foregroundStyle(.secondary)

            Link("Privacy Policy", destination: URL(string: "https://vibearbor-legal.vercel.app/privacy-policy.html")!)
                .font(.caption)

            Text("•")
                .font(.caption)
                .foregroundStyle(.secondary)

            Link("Apple EULA", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .foregroundStyle(.secondary)
    }

    // MARK: - Helpers

    private var selectedDescriptor: PlanDescriptor {
        Self.planDescriptors.first { $0.productID == selectedProductID } ?? Self.planDescriptors[0]
    }

    private var selectedProduct: EntitlementProductSummary? {
        entitlementGate.products.first { $0.id == selectedProductID.rawValue }
    }

    private func isTrialEligible(for product: EntitlementProductSummary?) -> Bool {
        product?.isEligibleForIntroOffer == true && product?.introTrialLabel != nil
    }

    private var disclosureText: String {
        if selectedDescriptor.isOneTimePurchase {
            if let price = selectedProduct?.displayPrice {
                return "One-time purchase of \(price) billed once to your Apple Account. Permanently unlocks all VibeArbor Pro features with no recurring subscription fees."
            }
            return "One-time non-consumable purchase billed once to your Apple Account at your local App Store price. Permanently unlocks all VibeArbor Pro features with no recurring subscription fees."
        }
        let periodWord = selectedDescriptor.periodWord
        if let product = selectedProduct {
            let price = product.displayPrice
            if isTrialEligible(for: product), let trialLabel = product.introTrialLabel {
                return "Includes a \(trialLabel), then renews automatically at \(price)/\(periodWord) unless cancelled at least 24 hours before the end of the current period. Payment is charged to your Apple Account at confirmation of purchase after the \(trialLabel). Cancel anytime in your Apple Account settings. After expiration, VibeArbor switches to Read & Export Only mode so you always keep access to your files."
            }
            return "Renews automatically at \(price)/\(periodWord) unless cancelled at least 24 hours before the end of the current period. Payment is charged to your Apple Account at confirmation of purchase. Cancel anytime in your Apple Account settings. After expiration, VibeArbor switches to Read & Export Only mode so you always keep access to your files."
        }
        return "Renews automatically each \(periodWord) at your local App Store price (with a free introductory trial for eligible accounts) unless cancelled at least 24 hours before the end of the current period. Payment is charged to your Apple Account at confirmation of purchase. After expiration, VibeArbor switches to Read & Export Only mode so you always keep access to your files."
    }

    private var primaryCTATitle: String {
        if selectedDescriptor.isOneTimePurchase {
            return selectedProduct.map { "Unlock Lifetime (\($0.displayPrice))" } ?? "Unlock Lifetime"
        }
        if isTrialEligible(for: selectedProduct), let trialLabel = selectedProduct?.introTrialLabel {
            return "Start \(trialLabel.capitalized)"
        }
        if let product = selectedProduct {
            return "Subscribe (\(product.displayPrice)\(selectedDescriptor.periodSuffix))"
        }
        return "Subscribe"
    }

    private func purchaseSelectedPlan() async {
        statusMessage = nil
        let outcome = await entitlementGate.purchase(productID: selectedProductID.rawValue)
        switch outcome {
        case .purchased:
            onUnlocked()
        case .pending:
            statusMessage = "Purchase is pending approval. VibeArbor will unlock automatically once approved."
        case .userCancelled:
            statusMessage = nil
        case .unverified, .failed:
            break
        }
    }

    private func restorePurchases() async {
        statusMessage = nil
        await entitlementGate.restorePurchases()
        if !entitlementGate.isReadOnly {
            onUnlocked()
        } else if entitlementGate.lastError == nil {
            statusMessage = "No active Pro purchases or trials were found for this Apple Account."
        }
    }

    private func handleOfferCodeRedemptionResult(_ result: Result<Void, Error>) {
        switch result {
        case .success:
            statusMessage = "Offer code redeemed. Refreshing VibeArbor Pro entitlements…"
            Task {
                await entitlementGate.refreshAll()
                if !entitlementGate.isReadOnly {
                    onUnlocked()
                } else if entitlementGate.lastError == nil {
                    statusMessage = "Offer code redeemed. Your Apple Account access has been refreshed."
                }
            }
        case let .failure(error):
            if isUserCancelledError(error) {
                statusMessage = "Offer code redemption was cancelled."
            } else {
                statusMessage = "Could not redeem offer code: \(error.localizedDescription)"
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

    private func planAccessibilityLabel(
        title: String,
        priceText: String,
        subtitle: String,
        badge: String?,
        isSelected: Bool
    ) -> String {
        var parts = [title, priceText, subtitle]
        if let badge, !badge.isEmpty {
            parts.append(badge)
        }
        if isSelected {
            parts.append("Selected")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - StoreKit Offer Code Redemption Modifier

private extension View {
    @ViewBuilder
    func applyOfferCodeRedemption(
        isPresented: Binding<Bool>,
        onResult: @escaping @MainActor (Result<Void, Error>) -> Void
    ) -> some View {
        #if os(iOS) && canImport(StoreKit)
        modifier(OfferCodeRedemptionModifier(isPresented: isPresented, onResult: onResult))
        #else
        self
        #endif
    }
}

#if os(iOS) && canImport(StoreKit)
private struct OfferCodeRedemptionModifier: ViewModifier {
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
