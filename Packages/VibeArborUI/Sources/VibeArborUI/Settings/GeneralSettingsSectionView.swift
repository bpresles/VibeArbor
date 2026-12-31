import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Appearance, keep-awake, and terminal/editor typography preferences section.
public struct GeneralSettingsSectionView: View {
    @Bindable private var preferencesStore: AppPreferencesStore
    @State private var statusBanner: String?

    public init(preferencesStore: AppPreferencesStore) {
        self.preferencesStore = preferencesStore
    }

    public var body: some View {
        Form {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            appearanceSection
            typographySection
            terminalInputSection
            editorFormattingSection
            livePreviewSection
            resetSection
        }
        .navigationTitle("General & Appearance")
    }

    // MARK: - Sections

    private var appearanceSection: some View {
        Section {
            Picker("Appearance", selection: $preferencesStore.appearanceMode) {
                ForEach(AppAppearanceMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.appearancePicker)

            Toggle("Keep Screen Awake During Agent Runs", isOn: $preferencesStore.keepAwakeDuringAgentRuns)
                .accessibilityIdentifier(VibeArborAccessibilityID.Settings.keepAwakeToggle)
        } header: {
            Text("Appearance & Power")
        } footer: {
            Text("Prevents iPadOS auto-lock while an Oh My Pi agent run or dev server session is actively executing.")
        }
    }

    private var typographySection: some View {
        Section {
            Picker("Terminal Font", selection: $preferencesStore.terminalFont) {
                ForEach(TerminalFontChoice.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.terminalFontPicker)

            Stepper(
                value: $preferencesStore.terminalFontSize,
                in: AppSettingsSnapshot.fontSizeRange,
                step: 0.5
            ) {
                HStack {
                    Text("Terminal Font Size")
                    Spacer()
                    Text("\(preferencesStore.terminalFontSize, specifier: "%.1f") pt")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.terminalFontSizeStepper)

            Stepper(
                value: $preferencesStore.editorFontSize,
                in: AppSettingsSnapshot.fontSizeRange,
                step: 0.5
            ) {
                HStack {
                    Text("Editor Font Size")
                    Spacer()
                    Text("\(preferencesStore.editorFontSize, specifier: "%.1f") pt")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.editorFontSizeStepper)
        } header: {
            Text("Typography")
        } footer: {
            Text("Font sizes apply live across terminal panes and code editors (10.0–24.0 pt).")
        }
    }

    private var terminalInputSection: some View {
        Section {
            Toggle("Use Option Key as Meta (Esc+)", isOn: $preferencesStore.terminalOptionAsMetaKey)
                .accessibilityIdentifier(VibeArborAccessibilityID.Settings.terminalOptionAsMetaToggle)
        } header: {
            Text("Terminal Keyboard")
        } footer: {
            Text("Off by default so international keyboards (French, German, etc.) can type Option-composed characters such as {, }, [, ], |, \\, and € in Terminal and Oh My Pi. You can also toggle it per terminal from the accessory bar or with ⌘⌥O.")
        }
    }

    private var editorFormattingSection: some View {
        Section {
            Picker("Formatter", selection: $preferencesStore.editorFormatter) {
                ForEach(EditorFormatterPreference.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.formatterPicker)

            Toggle("Format on Save", isOn: $preferencesStore.editorFormatOnSave)
                .accessibilityIdentifier(VibeArborAccessibilityID.Settings.formatOnSaveToggle)
        } header: {
            Text("Code Formatting")
        } footer: {
            Text("Auto chooses Biome when biome.json exists, Prettier when .prettierrc exists, or Biome native as fallback. Format on Save is off by default.")
        }
    }

    private var livePreviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("⎇ main │ ✓ clean")
                    .font(resolvedTerminalPreviewFont)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.secondary.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                if preferencesStore.terminalFont == .hackNerdFont && !isHackNerdFontAvailable {
                    Label(
                        "Hack Nerd Font Mono (\(TerminalFontChoice.hackNerdFont.postScriptName)) is not registered in this preview/host; falling back to system monospace.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Live Terminal Preview")
        }
    }

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                resetAppearanceAndTypography()
            } label: {
                Label("Reset Appearance & Typography", systemImage: "arrow.counterclockwise")
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.resetGeneralButton)
        } footer: {
            Text("Restores theme, keep-awake, and font settings to defaults without altering Git identity or agent cost limits.")
        }
    }

    // MARK: - Helpers

    private var isHackNerdFontAvailable: Bool {
        #if os(iOS)
        return UIFont(name: TerminalFontChoice.hackNerdFont.postScriptName, size: preferencesStore.terminalFontSize) != nil
        #elseif os(macOS)
        return NSFont(name: TerminalFontChoice.hackNerdFont.postScriptName, size: preferencesStore.terminalFontSize) != nil
        #else
        return false
        #endif
    }

    private var resolvedTerminalPreviewFont: Font {
        let size = CGFloat(preferencesStore.terminalFontSize)
        #if os(iOS)
        if let uiFont = UIFont(name: preferencesStore.terminalFont.postScriptName, size: size) {
            return Font(uiFont)
        }
        return Font(UIFont.monospacedSystemFont(ofSize: size, weight: .regular))
        #elseif os(macOS)
        if let nsFont = NSFont(name: preferencesStore.terminalFont.postScriptName, size: size) {
            return Font(nsFont)
        }
        return Font(NSFont.monospacedSystemFont(ofSize: size, weight: .regular))
        #else
        return .system(size: size, design: .monospaced)
        #endif
    }

    private func resetAppearanceAndTypography() {
        let defaults = AppSettingsSnapshot()
        preferencesStore.appearanceMode = defaults.appearanceMode
        preferencesStore.keepAwakeDuringAgentRuns = defaults.keepAwakeDuringAgentRuns
        preferencesStore.terminalFont = defaults.terminalFont
        preferencesStore.terminalFontSize = defaults.terminalFontSize
        preferencesStore.editorFontSize = defaults.editorFontSize
        statusBanner = "Appearance and typography preferences restored to defaults."
    }
}
