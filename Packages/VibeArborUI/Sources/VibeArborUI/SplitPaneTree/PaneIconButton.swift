import SwiftUI

/// Visual style variants for shared touch-friendly icon-only pane toolbar controls.
public enum PaneIconButtonStyleVariant {
    case standard
    case active
    case prominent
    case warning
    case destructive

    var backgroundColor: Color {
        switch self {
        case .standard:
            #if canImport(UIKit)
            return Color(.tertiarySystemFill)
            #else
            return Color.secondary.opacity(0.14)
            #endif
        case .active:
            return Color.accentColor.opacity(0.18)
        case .prominent:
            return Color.accentColor
        case .warning:
            return Color.orange.opacity(0.18)
        case .destructive:
            return Color.red.opacity(0.16)
        }
    }

    var foregroundColor: Color {
        switch self {
        case .standard:
            return .primary
        case .active:
            return .accentColor
        case .prominent:
            return .white
        case .warning:
            return .orange
        case .destructive:
            return .red
        }
    }
}

/// Reusable square touch-friendly (`36×36 pt` default) icon-only toolbar button shared across `VibeArborUI` panes.
public struct PaneIconButton: View {
    private let systemImage: String
    private let variant: PaneIconButtonStyleVariant
    private let size: CGFloat
    private let isBusy: Bool
    private let isDisabled: Bool
    private let accessibilityLabel: String
    private let accessibilityIdentifier: String?
    private let help: String
    private let action: () -> Void

    public init(
        systemImage: String,
        variant: PaneIconButtonStyleVariant = .standard,
        size: CGFloat = 36,
        isBusy: Bool = false,
        isDisabled: Bool = false,
        accessibilityLabel: String,
        accessibilityIdentifier: String? = nil,
        help: String,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.variant = variant
        self.size = size
        self.isBusy = isBusy
        self.isDisabled = isDisabled
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.help = help
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            PaneIconChrome(
                systemImage: systemImage,
                variant: variant,
                size: size,
                isBusy: isBusy,
                isDisabled: isDisabled
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityLabel)
        .modifier(OptionalAccessibilityIdentifierModifier(identifier: accessibilityIdentifier))
        .help(help)
    }
}

/// Touch-friendly `Menu` label matching `PaneIconButton` geometry and surface styling.
public struct PaneIconMenuLabel: View {
    private let systemImage: String
    private let variant: PaneIconButtonStyleVariant
    private let size: CGFloat
    private let isDisabled: Bool

    public init(
        systemImage: String,
        variant: PaneIconButtonStyleVariant = .standard,
        size: CGFloat = 36,
        isDisabled: Bool = false
    ) {
        self.systemImage = systemImage
        self.variant = variant
        self.size = size
        self.isDisabled = isDisabled
    }

    public var body: some View {
        PaneIconChrome(
            systemImage: systemImage,
            variant: variant,
            size: size,
            isBusy: false,
            isDisabled: isDisabled
        )
        .fixedSize()
    }
}

/// Compact touch-friendly icon + badge button (`minWidth: 36, minHeight: 36`) for counts such as
/// Diagnostics and Browser DevTools error badges.
struct PaneIconBadgeButton: View {
    private let systemImage: String
    private let iconTint: Color?
    private let badgeText: String?
    private let badgeFill: Color?
    private let badgeTextColor: Color
    private let variant: PaneIconButtonStyleVariant
    private let isDisabled: Bool
    private let accessibilityLabel: String
    private let accessibilityIdentifier: String?
    private let help: String
    private let action: () -> Void

    init(
        systemImage: String,
        iconTint: Color? = nil,
        badgeText: String? = nil,
        badgeFill: Color? = nil,
        badgeTextColor: Color = .primary,
        variant: PaneIconButtonStyleVariant = .standard,
        isDisabled: Bool = false,
        accessibilityLabel: String,
        accessibilityIdentifier: String? = nil,
        help: String,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.iconTint = iconTint
        self.badgeText = badgeText
        self.badgeFill = badgeFill
        self.badgeTextColor = badgeTextColor
        self.variant = variant
        self.isDisabled = isDisabled
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(iconTint ?? variant.foregroundColor)

                if let badgeText, !badgeText.isEmpty {
                    if let badgeFill {
                        Text(badgeText)
                            .font(.caption2.monospacedDigit().weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(badgeFill, in: Capsule())
                            .foregroundStyle(badgeTextColor)
                    } else {
                        Text(badgeText)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(badgeTextColor)
                    }
                }
            }
            .padding(.horizontal, badgeText == nil ? 0 : 8)
            .frame(minWidth: 36, minHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(variant.backgroundColor)
            )
            .opacity(isDisabled ? 0.45 : 1.0)
            .contentShape(Rectangle())
            #if os(iOS)
            .hoverEffect(.automatic)
            #endif
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityLabel)
        .modifier(OptionalAccessibilityIdentifierModifier(identifier: accessibilityIdentifier))
        .help(help)
    }
}

private struct OptionalAccessibilityIdentifierModifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

private struct PaneIconChrome: View {
    let systemImage: String
    let variant: PaneIconButtonStyleVariant
    let size: CGFloat
    let isBusy: Bool
    let isDisabled: Bool

    var body: some View {
        Group {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .tint(variant.foregroundColor)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(variant.foregroundColor)
            }
        }
        .frame(width: size, height: size)
        .frame(minWidth: size, minHeight: size)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(variant.backgroundColor)
        )
        .opacity(isDisabled ? 0.45 : 1.0)
        .contentShape(Rectangle())
        #if os(iOS)
        .hoverEffect(.automatic)
        #endif
    }
}
