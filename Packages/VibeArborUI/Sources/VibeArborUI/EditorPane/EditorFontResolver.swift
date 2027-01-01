import Foundation
import SwiftUI
import VibeArborContracts

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Resolves code editor fonts across iOS and macOS with safe fallbacks for system SF Mono
/// and metric-preserving bold resolution for bundled Hack Nerd Font Mono.
public enum EditorFontResolver {
    public static func swiftUIFont(
        for choice: EditorFontChoice,
        size: CGFloat,
        weight: Font.Weight = .regular
    ) -> Font {
        #if os(iOS)
        return Font(uiFont(for: choice, size: size, weight: uiWeight(for: weight)))
        #elseif os(macOS)
        return Font(nsFont(for: choice, size: size, weight: nsWeight(for: weight)))
        #else
        return .system(size: size, weight: weight, design: .monospaced)
        #endif
    }

    public static func isFontAvailable(_ choice: EditorFontChoice, size: CGFloat = 13.5) -> Bool {
        switch choice {
        case .sfMono:
            return true
        case .hackNerdFont, .menlo:
            #if os(iOS)
            return UIFont(name: choice.postScriptName, size: size) != nil
            #elseif os(macOS)
            return NSFont(name: choice.postScriptName, size: size) != nil
            #else
            return false
            #endif
        }
    }

    #if os(iOS)
    public static func uiFont(
        for choice: EditorFontChoice,
        size: CGFloat,
        weight: UIFont.Weight = .regular
    ) -> UIFont {
        switch choice {
        case .sfMono:
            // Always use monospacedSystemFont on iOS 26 (UIFont(name: "SFMono-Regular", ...) can return nil).
            return UIFont.monospacedSystemFont(ofSize: size, weight: weight)

        case .hackNerdFont:
            guard let regular = UIFont(name: choice.postScriptName, size: size) else {
                return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
            }
            if weight >= .semibold,
               let boldDescriptor = regular.fontDescriptor.withSymbolicTraits(.traitBold)
            {
                let candidate = UIFont(descriptor: boldDescriptor, size: size)
                if candidate.familyName == regular.familyName {
                    return candidate
                }
            }
            return regular

        case .menlo:
            let targetName = weight >= .semibold ? "Menlo-Bold" : choice.postScriptName
            return UIFont(name: targetName, size: size)
                ?? UIFont(name: choice.postScriptName, size: size)
                ?? UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
    }

    public static func gutterFont(
        forEditorFont choice: EditorFontChoice,
        editorFontSize: CGFloat
    ) -> UIFont {
        let clampedSize = min(13.5, max(10.0, editorFontSize - 2.0))
        return uiFont(for: choice, size: clampedSize, weight: .regular)
    }

    private static func uiWeight(for weight: Font.Weight) -> UIFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }
    #elseif os(macOS)
    public static func nsFont(
        for choice: EditorFontChoice,
        size: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSFont {
        switch choice {
        case .sfMono:
            return NSFont.monospacedSystemFont(ofSize: size, weight: weight)

        case .hackNerdFont:
            guard let regular = NSFont(name: choice.postScriptName, size: size) else {
                return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            }
            if weight >= .semibold {
                let boldDescriptor = regular.fontDescriptor.withSymbolicTraits(.bold)
                if let candidate = NSFont(descriptor: boldDescriptor, size: size),
                   candidate.familyName == regular.familyName
                {
                    return candidate
                }
            }
            return regular

        case .menlo:
            let targetName = weight >= .semibold ? "Menlo-Bold" : choice.postScriptName
            return NSFont(name: targetName, size: size)
                ?? NSFont(name: choice.postScriptName, size: size)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
    }

    public static func gutterFont(
        forEditorFont choice: EditorFontChoice,
        editorFontSize: CGFloat
    ) -> NSFont {
        let clampedSize = min(13.5, max(10.0, editorFontSize - 2.0))
        return nsFont(for: choice, size: clampedSize, weight: .regular)
    }

    private static func nsWeight(for weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }
    #endif
}
