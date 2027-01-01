import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Code editor typography, formatting, and AI inline autocomplete preferences section.
public struct CodeEditorSettingsSectionView: View {
    @Environment(\.openURL) private var openURL

    @Bindable private var preferencesStore: AppPreferencesStore
    private let copilotAuthStore: GitHubCopilotAuthStore
    private let copilotClient: GitHubCopilotClient

    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var copilotAccount: GitHubCopilotAccountMetadata?
    @State private var activeDeviceCode: GitHubDeviceCodeResponse?
    @State private var isStartingDeviceFlow: Bool = false
    @State private var isPollingDeviceFlow: Bool = false
    @State private var isVerifyingConnection: Bool = false
    @State private var devicePollingTask: Task<Void, Never>?

    @State private var githubHost: String = GitHubCopilotAuthStore.defaultHostURL
    @State private var oauthClientIDOverride: String = ""
    @State private var selectedModelPreset: CopilotModelPreset = .auto
    @State private var customModelEngine: String = ""
    @State private var isAdvancedExpanded: Bool = false

    public init(
        preferencesStore: AppPreferencesStore,
        copilotAuthStore: GitHubCopilotAuthStore = GitHubCopilotAuthStore(),
        copilotClient: GitHubCopilotClient = GitHubCopilotClient()
    ) {
        self.preferencesStore = preferencesStore
        self.copilotAuthStore = copilotAuthStore
        self.copilotClient = copilotClient
    }

    public var body: some View {
        Form {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.statusBanner)
                }
            }

            if let errorBanner {
                Section {
                    Label(errorBanner, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.errorBanner)
                }
            }

            typographySection
            livePreviewSection
            codeFormattingSection
            copilotSection
            resetSection
        }
        .navigationTitle("Code Editor")
        .onAppear {
            loadCopilotState()
            syncModelSelectionFromPreferences()
        }
        .onDisappear {
            cancelDeviceFlowPolling()
        }
        .onChange(of: preferencesStore.editorCopilotModel) { _, _ in
            syncModelSelectionFromPreferences()
        }
    }

    // MARK: - Sections

    private var typographySection: some View {
        Section {
            Picker("Editor Font", selection: $preferencesStore.editorFont) {
                ForEach(EditorFontChoice.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.editorFontPicker)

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
            Text("Editor font family and size apply live across all open code editors (10.0–24.0 pt).")
        }
    }

    private var livePreviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("func greet(name: String) -> String {\n    return \"Hello, \\(name)!\"\n}")
                    .font(
                        EditorFontResolver.swiftUIFont(
                            for: preferencesStore.editorFont,
                            size: CGFloat(preferencesStore.editorFontSize)
                        )
                    )
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.secondary.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                if preferencesStore.editorFont == .hackNerdFont
                    && !EditorFontResolver.isFontAvailable(
                        .hackNerdFont,
                        size: CGFloat(preferencesStore.editorFontSize)
                    )
                {
                    Label(
                        "Hack Nerd Font Mono is unavailable on this device; falling back to system monospace.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Live Editor Preview")
        }
    }

    private var codeFormattingSection: some View {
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

    private var copilotSection: some View {
        Section {
            Toggle("Enable Inline Suggestions", isOn: $preferencesStore.editorCopilotEnabled)
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.enabledToggle)

            if let account = copilotAccount {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("@\(account.username)")
                            .font(.body.weight(.medium))
                            .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.statusBadge)
                        Text(account.hostURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let planBadge = formattedPlanBadge(plan: account.plan, sku: account.sku) {
                        Text(planBadge)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                            .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.planBadge)
                    }
                }

                Button {
                    Task {
                        await testCopilotConnection()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isVerifyingConnection {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield")
                        }
                        Text("Test Connection")
                    }
                }
                .disabled(isVerifyingConnection)
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.testConnectionButton)

                Button(role: .destructive) {
                    Task {
                        await signOutCopilot()
                    }
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.signOutButton)
            } else if let device = activeDeviceCode {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Enter this 8-character code on GitHub:")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text(device.userCode)
                            .font(.title2.monospaced().bold())
                            .textSelection(.enabled)
                            .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.userCodeLabel)
                        Spacer()
                        Button("Copy Code") {
                            copyToClipboard(device.userCode)
                            statusBanner = "Copied device code."
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.copyCodeButton)
                    }

                    HStack(spacing: 10) {
                        Button {
                            if let url = URL(string: device.verificationURI) {
                                openURL(url)
                            }
                        } label: {
                            Label("Open GitHub in Safari", systemImage: "safari")
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.openGitHubButton)

                        Button("Cancel", role: .cancel) {
                            cancelDeviceFlowPolling()
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.cancelSignInButton)
                    }

                    if isPollingDeviceFlow {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Waiting for GitHub authorization…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    startCopilotDeviceFlow()
                } label: {
                    if isStartingDeviceFlow {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Starting GitHub sign-in…")
                        }
                    } else {
                        Label("Sign in with GitHub Copilot", systemImage: "sparkles")
                    }
                }
                .disabled(isStartingDeviceFlow)
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.signInButton)
            }

            DisclosureGroup("Advanced", isExpanded: $isAdvancedExpanded) {
                TextField("OAuth Client ID Override", text: $oauthClientIDOverride)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .font(.subheadline.monospaced())
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.oauthClientIDField)

                TextField("GitHub Host", text: $githubHost)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .font(.subheadline.monospaced())
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.githubHostField)

                Picker("Model", selection: $selectedModelPreset) {
                    ForEach(CopilotModelPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.modelPicker)
                .onChange(of: selectedModelPreset) { _, newPreset in
                    applySelectedModelPreset(newPreset)
                }

                if selectedModelPreset == .custom {
                    TextField("Custom Model Engine", text: $customModelEngine)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .font(.subheadline.monospaced())
                        .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.customModelField)
                        .onChange(of: customModelEngine) { _, newValue in
                            guard selectedModelPreset == .custom else { return }
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                preferencesStore.editorCopilotModel = trimmed
                            }
                        }
                }

                Stepper(
                    value: $preferencesStore.editorCopilotDebounceMs,
                    in: AppSettingsSnapshot.copilotDebounceRange,
                    step: 50
                ) {
                    HStack {
                        Text("Suggestion Delay")
                        Spacer()
                        Text("\(preferencesStore.editorCopilotDebounceMs) ms")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.debounceStepper)

                Toggle("Block Sensitive Files (.env, keys, secrets)", isOn: $preferencesStore.editorCopilotBlockSensitiveFiles)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.blockSensitiveFilesToggle)
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Copilot.advancedDisclosure)
        } header: {
            Text("GitHub Copilot (AI Inline Autocomplete)")
        } footer: {
            Text("Local editor autocomplete stays active whether Copilot is on or off. Sensitive files such as .env files, private keys, and credentials are excluded automatically when protection is enabled.")
        }
    }

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                resetCodeEditorSettings()
            } label: {
                Label("Reset Code Editor Settings", systemImage: "arrow.counterclockwise")
            }
            .accessibilityIdentifier(VibeArborAccessibilityID.Settings.resetCodeEditorButton)
        } footer: {
            Text("Restores editor font, formatting, and inline suggestion preferences to defaults without signing out of any connected Copilot account.")
        }
    }

    // MARK: - Helpers

    private func loadCopilotState() {
        copilotAccount = try? copilotAuthStore.loadAccount()
        if let account = copilotAccount {
            githubHost = account.hostURL
            if account.oauthClientID != GitHubCopilotAuthStore.defaultOAuthClientID {
                oauthClientIDOverride = account.oauthClientID
            }
        }
    }

    private func syncModelSelectionFromPreferences() {
        let model = preferencesStore.editorCopilotModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedModelPreset == .custom,
           customModelEngine.trimmingCharacters(in: .whitespacesAndNewlines) == model
        {
            return
        }
        let lower = model.lowercased()
        if lower.isEmpty || lower == CopilotModelPreset.auto.rawValue {
            selectedModelPreset = .auto
        } else if lower == CopilotModelPreset.gpt41Copilot.rawValue {
            selectedModelPreset = .gpt41Copilot
        } else if lower == CopilotModelPreset.gpt4oCopilot.rawValue {
            selectedModelPreset = .gpt4oCopilot
        } else {
            selectedModelPreset = .custom
            if customModelEngine != model {
                customModelEngine = model
            }
        }
    }

    private func applySelectedModelPreset(_ preset: CopilotModelPreset) {
        switch preset {
        case .auto:
            preferencesStore.editorCopilotModel = CopilotModelPreset.auto.rawValue
        case .gpt41Copilot:
            preferencesStore.editorCopilotModel = CopilotModelPreset.gpt41Copilot.rawValue
        case .gpt4oCopilot:
            preferencesStore.editorCopilotModel = CopilotModelPreset.gpt4oCopilot.rawValue
        case .custom:
            let trimmed = customModelEngine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                preferencesStore.editorCopilotModel = trimmed
            }
        }
    }

    private func startCopilotDeviceFlow() {
        errorBanner = nil
        statusBanner = nil
        cancelDeviceFlowPolling()

        let resolvedHost = githubHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? GitHubCopilotAuthStore.defaultHostURL
            : githubHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedClientID = oauthClientIDOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? GitHubCopilotAuthStore.defaultOAuthClientID
            : oauthClientIDOverride.trimmingCharacters(in: .whitespacesAndNewlines)

        isStartingDeviceFlow = true
        devicePollingTask = Task {
            do {
                let device = try await copilotClient.startDeviceFlow(
                    hostURL: resolvedHost,
                    clientID: resolvedClientID
                )
                isStartingDeviceFlow = false
                guard !Task.isCancelled else { return }
                activeDeviceCode = device
                isPollingDeviceFlow = true

                let metadata = try await copilotClient.completeDeviceFlow(
                    hostURL: resolvedHost,
                    clientID: resolvedClientID,
                    deviceCode: device.deviceCode,
                    intervalSeconds: device.interval
                )
                guard !Task.isCancelled else { return }
                activeDeviceCode = nil
                isPollingDeviceFlow = false
                copilotAccount = metadata
                statusBanner = "Connected GitHub Copilot as @\(metadata.username)."
            } catch is CancellationError {
                isStartingDeviceFlow = false
                isPollingDeviceFlow = false
                activeDeviceCode = nil
            } catch {
                isStartingDeviceFlow = false
                isPollingDeviceFlow = false
                activeDeviceCode = nil
                if !Task.isCancelled {
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func cancelDeviceFlowPolling() {
        devicePollingTask?.cancel()
        devicePollingTask = nil
        isStartingDeviceFlow = false
        isPollingDeviceFlow = false
        activeDeviceCode = nil
    }

    private func testCopilotConnection() async {
        errorBanner = nil
        statusBanner = nil
        isVerifyingConnection = true
        defer { isVerifyingConnection = false }

        do {
            let updated = try await copilotClient.verifyConnection()
            copilotAccount = updated
            statusBanner = "Copilot connection verified for @\(updated.username)."
        } catch {
            errorBanner = error.localizedDescription
            loadCopilotState()
        }
    }

    private func signOutCopilot() async {
        errorBanner = nil
        statusBanner = nil
        cancelDeviceFlowPolling()
        do {
            try await copilotClient.signOut()
            copilotAccount = nil
            statusBanner = "Signed out of GitHub Copilot."
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func formattedPlanBadge(plan: String?, sku: String?) -> String? {
        let raw = (plan?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (sku?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        guard let raw else { return nil }
        switch raw.lowercased() {
        case "pro", "individual", "copilot_for_individuals":
            return "Pro"
        case "business", "copilot_for_business":
            return "Business"
        case "enterprise", "copilot_for_enterprise":
            return "Enterprise"
        case "free", "copilot_free":
            return "Free"
        default:
            let sanitized = raw.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return sanitized.isEmpty ? nil : sanitized
        }
    }

    private func copyToClipboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
    }

    private func resetCodeEditorSettings() {
        let defaults = AppSettingsSnapshot()
        preferencesStore.editorFont = defaults.editorFont
        preferencesStore.editorFontSize = defaults.editorFontSize
        preferencesStore.editorFormatter = defaults.editorFormatter
        preferencesStore.editorFormatOnSave = defaults.editorFormatOnSave
        preferencesStore.editorCopilotEnabled = defaults.editorCopilotEnabled
        preferencesStore.editorCopilotModel = defaults.editorCopilotModel
        preferencesStore.editorCopilotDebounceMs = defaults.editorCopilotDebounceMs
        preferencesStore.editorCopilotBlockSensitiveFiles = defaults.editorCopilotBlockSensitiveFiles
        errorBanner = nil
        statusBanner = "Code editor preferences restored to defaults."
    }
}
