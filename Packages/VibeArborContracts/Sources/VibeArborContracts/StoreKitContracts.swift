import Foundation

/// App Store / StoreKit 2 product identifiers for VibeArbor Pro.
public enum VibeArborProductID: String, Codable, Sendable, Equatable, CaseIterable {
    case monthly = "app.vibearbor.pro.monthly"
    case yearly = "app.vibearbor.pro.yearly"
    case lifetime = "app.vibearbor.pro.lifetime"
}

/// Reason a user is currently restricted to read-only and export mode.
public enum ReadOnlyReason: String, Codable, Sendable, Equatable, CaseIterable {
    case trialNotStarted
    case subscriptionExpired
    case revoked
    case unverified
}

/// Resolved StoreKit 2 entitlement state governing mutating and execution capabilities.
public enum EntitlementStatus: Codable, Sendable, Equatable {
    case activeTrial(productID: String, expirationDate: Date, willAutoRenew: Bool)
    case activeSubscription(productID: String, expirationDate: Date, willAutoRenew: Bool)
    case lifetimeUnlocked
    case readAndExportOnly(reason: ReadOnlyReason)

    /// Whether workspace mutations (edits, commits, file writes) are permitted.
    public var canMutate: Bool {
        switch self {
        case .activeTrial, .activeSubscription, .lifetimeUnlocked:
            return true
        case .readAndExportOnly:
            return false
        }
    }

    /// Whether runtime execution (terminals, Bun, agent workers) is permitted.
    public var canExecute: Bool {
        switch self {
        case .activeTrial, .activeSubscription, .lifetimeUnlocked:
            return true
        case .readAndExportOnly:
            return false
        }
    }

    /// Whether the app is currently operating in Read & Export Only mode.
    public var isReadOnly: Bool {
        !canMutate
    }

    /// Short human-readable badge string for display in status bars and paywall headers.
    public var badgeText: String {
        switch self {
        case .activeTrial:
            return "Pro Trial"
        case .activeSubscription:
            return "Pro"
        case .lifetimeUnlocked:
            return "Pro Lifetime"
        case .readAndExportOnly:
            return "Read & Export Only"
        }
    }
}
