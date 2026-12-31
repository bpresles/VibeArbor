import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore

/// Manages remote HTTP Streamable & SSE MCP server configurations with device-only Keychain auth secrets.
public struct MCPServersSettingsView: View {
    private let mcpServerStore: MCPServerStore
    private let onMCPServersChanged: @Sendable () -> Void

    @State private var servers: [MCPServerRecord] = []
    @State private var hasSecretByServerID: [UUID: Bool] = [:]
    @State private var editingServerID: UUID?
    @State private var editingHasStoredSecret = false
    @State private var clearStoredSecret = false

    @State private var nameInput = ""
    @State private var transportInput = "http"
    @State private var urlInput = ""
    @State private var isLANEndpoint = false
    @State private var allowPlaintextLAN = false
    @State private var authHeaderNameInput = ""
    @State private var authSecretInput = ""
    @State private var requireBiometrics = false

    @State private var testingServerID: UUID?
    @State private var isTestingEditor = false
    @State private var statusBanner: String?
    @State private var errorBanner: String?

    public init(
        mcpServerStore: MCPServerStore = MCPServerStore(),
        onMCPServersChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.mcpServerStore = mcpServerStore
        self.onMCPServersChanged = onMCPServersChanged
    }

    public var body: some View {
        Form {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            if let errorBanner {
                Section {
                    Label(errorBanner, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(VibeArborAccessibilityID.MCPServers.errorBanner)
                }
            }

            savedServersSection
            serverEditorSection
        }
        .navigationTitle("MCP Servers")
        .task {
            reloadServers()
        }
    }

    // MARK: - Saved Servers

    private var savedServersSection: some View {
        Section {
            if servers.isEmpty {
                Text("No remote MCP servers configured yet. Add an HTTP Streamable or SSE endpoint below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(servers) { record in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(record.name)
                                .font(.headline)

                            Text(record.transport.uppercased())
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())

                            if hasSecretByServerID[record.id] == true {
                                Label("Keychain", systemImage: "key.fill")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.purple.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.purple)
                            }

                            Spacer()

                            Toggle(
                                "Enabled",
                                isOn: Binding(
                                    get: { record.enabled },
                                    set: { newValue in
                                        setServerEnabled(newValue, for: record)
                                    }
                                )
                            )
                            .labelsHidden()
                        }

                        Text(record.url)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        HStack(spacing: 10) {
                            Button {
                                Task { await testSavedServer(record) }
                            } label: {
                                if testingServerID == record.id {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("Test")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(testingServerID != nil || isTestingEditor)

                            Button("Edit") {
                                loadIntoEditor(record)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer()

                            Button(role: .destructive) {
                                deleteServer(record)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(VibeArborAccessibilityID.MCPServers.serverRow(name: record.name))
                }
            }
        } header: {
            Text("Configured MCP Servers")
        }
    }

    // MARK: - Server Editor

    private var serverEditorSection: some View {
        Section {
            TextField("Server Name (e.g. Context7)", text: $nameInput)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityIdentifier(VibeArborAccessibilityID.MCPServers.nameField)

            Picker("Transport", selection: $transportInput) {
                Text("HTTP Streamable").tag("http")
                Text("SSE").tag("sse")
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier(VibeArborAccessibilityID.MCPServers.transportPicker)

            TextField("Endpoint URL (https://... or LAN http://...)", text: $urlInput)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .accessibilityIdentifier(VibeArborAccessibilityID.MCPServers.urlField)

            Toggle("LAN / Tailscale Endpoint", isOn: $isLANEndpoint)
                .onChange(of: isLANEndpoint) { _, enabled in
                    if !enabled {
                        allowPlaintextLAN = false
                    }
                }
            if isLANEndpoint {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Allow Plaintext HTTP (Local LAN / .local Only)", isOn: $allowPlaintextLAN)
                        .font(.caption)
                    Text("For Tailscale VPN, enable HTTPS via 'tailscale serve' and use https://<host>.ts.net (iOS ATS blocks plaintext HTTP on 100.64.0.0/10).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("Auth Header Name (Optional, e.g. Authorization)", text: $authHeaderNameInput)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

            SecureField(
                editingServerID != nil && editingHasStoredSecret && !clearStoredSecret
                    ? "Stored in Keychain — type to replace"
                    : "Auth Header Secret (Optional, e.g. Bearer ...)",
                text: $authSecretInput
            )
            .textFieldStyle(.roundedBorder)
            .disabled(clearStoredSecret)

            if editingServerID != nil && editingHasStoredSecret {
                Toggle("Remove Stored Secret on Save", isOn: $clearStoredSecret)
                    .font(.caption)
                    .tint(.red)
                    .onChange(of: clearStoredSecret) { _, shouldClear in
                        if shouldClear {
                            authSecretInput = ""
                        }
                    }
            }

            Toggle("Gate Secret with Face ID / Biometrics", isOn: $requireBiometrics)

            HStack(spacing: 12) {
                Button {
                    saveServer()
                } label: {
                    Label(
                        editingServerID == nil ? "Save Server" : "Update Server",
                        systemImage: "checkmark.shield.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .accessibilityIdentifier(VibeArborAccessibilityID.MCPServers.saveButton)

                Button {
                    Task { await testEditorServer() }
                } label: {
                    if isTestingEditor {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Test", systemImage: "bolt.horizontal.circle")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(
                    isTestingEditor
                        || testingServerID != nil
                        || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )

                if editingServerID != nil {
                    Button("Cancel") {
                        resetEditor()
                    }
                    .buttonStyle(.bordered)
                }
            }
        } header: {
            Text(editingServerID == nil ? "Add Remote MCP Server" : "Edit Remote MCP Server")
        } footer: {
            Text("Local `stdio` MCP servers are unavailable on iPadOS per App Store Guideline 2.5.2. Auth header secrets are stored strictly in device-only Keychain and never mirrored to `mcp.json`.")
        }
    }

    // MARK: - Actions

    private func reloadServers() {
        do {
            let loaded = try mcpServerStore.listServers()
            servers = loaded
            var secretMap: [UUID: Bool] = [:]
            secretMap.reserveCapacity(loaded.count)
            for record in loaded {
                secretMap[record.id] = mcpServerStore.hasStoredSecret(for: record)
            }
            hasSecretByServerID = secretMap
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func loadIntoEditor(_ record: MCPServerRecord) {
        editingServerID = record.id
        nameInput = record.name
        transportInput = record.transport == "sse" ? "sse" : "http"
        urlInput = record.url
        isLANEndpoint = record.isLANEndpoint
        allowPlaintextLAN = record.allowPlaintextLAN
        authHeaderNameInput = record.authHeaderName ?? ""
        authSecretInput = ""
        editingHasStoredSecret = mcpServerStore.hasStoredSecret(for: record)
        clearStoredSecret = false
        requireBiometrics = false
        statusBanner = nil
        errorBanner = nil
    }

    private func resetEditor() {
        editingServerID = nil
        editingHasStoredSecret = false
        clearStoredSecret = false
        nameInput = ""
        transportInput = "http"
        urlInput = ""
        isLANEndpoint = false
        allowPlaintextLAN = false
        authHeaderNameInput = ""
        authSecretInput = ""
        requireBiometrics = false
    }

    private func buildEditorRecord() -> MCPServerRecord {
        let id = editingServerID ?? UUID()
        let existing = editingServerID.flatMap { editID in servers.first(where: { $0.id == editID }) }
        let trimmedHeader = authHeaderNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPServerRecord(
            id: id,
            name: nameInput,
            transport: transportInput,
            url: urlInput,
            enabled: existing?.enabled ?? true,
            isLANEndpoint: isLANEndpoint,
            allowPlaintextLAN: isLANEndpoint ? allowPlaintextLAN : false,
            authHeaderName: trimmedHeader.isEmpty ? nil : trimmedHeader,
            authHeaderKeychainTag: existing?.authHeaderKeychainTag
        )
    }

    private func saveServer() {
        errorBanner = nil
        statusBanner = nil

        let record = buildEditorRecord()
        let secretToSave: String?
        if editingServerID != nil {
            if clearStoredSecret {
                secretToSave = ""
            } else {
                let trimmed = authSecretInput.trimmingCharacters(in: .whitespacesAndNewlines)
                secretToSave = trimmed.isEmpty ? nil : authSecretInput
            }
        } else {
            let trimmed = authSecretInput.trimmingCharacters(in: .whitespacesAndNewlines)
            secretToSave = trimmed.isEmpty ? nil : authSecretInput
        }

        do {
            let saved = try mcpServerStore.saveServer(
                record,
                authHeaderValue: secretToSave,
                requireBiometrics: requireBiometrics
            )
            statusBanner = "Saved MCP server '\(saved.name)'."
            resetEditor()
            reloadServers()
            onMCPServersChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func setServerEnabled(_ enabled: Bool, for record: MCPServerRecord) {
        errorBanner = nil
        do {
            try mcpServerStore.setEnabled(enabled, id: record.id)
            reloadServers()
            onMCPServersChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func deleteServer(_ record: MCPServerRecord) {
        errorBanner = nil
        do {
            try mcpServerStore.deleteServer(id: record.id)
            if editingServerID == record.id {
                resetEditor()
            }
            statusBanner = "Deleted MCP server '\(record.name)'."
            reloadServers()
            onMCPServersChanged()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func testSavedServer(_ record: MCPServerRecord) async {
        testingServerID = record.id
        defer { testingServerID = nil }
        errorBanner = nil
        statusBanner = nil

        let outcome = await mcpServerStore.testServerConnection(record)
        applyTestOutcome(outcome, serverName: record.name)
    }

    private func testEditorServer() async {
        isTestingEditor = true
        defer { isTestingEditor = false }
        errorBanner = nil
        statusBanner = nil

        let record = buildEditorRecord()
        let trimmedSecret = authSecretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let overrideSecret: String?
        if clearStoredSecret {
            overrideSecret = ""
        } else if !trimmedSecret.isEmpty {
            overrideSecret = trimmedSecret
        } else {
            overrideSecret = nil
        }
        let outcome = await mcpServerStore.testServerConnection(
            record,
            overrideAuthHeaderValue: overrideSecret
        )
        applyTestOutcome(outcome, serverName: record.name.isEmpty ? record.url : record.name)
    }

    private func applyTestOutcome(_ outcome: MCPResolveOutcome, serverName: String) {
        if outcome.ok {
            let transportInfo = outcome.transport ?? "http"
            if let sessionId = outcome.sessionId, !sessionId.isEmpty {
                statusBanner = "MCP '\(serverName)' connected (\(transportInfo), session \(sessionId))."
            } else {
                statusBanner = "MCP '\(serverName)' connected (\(transportInfo))."
            }
        } else {
            errorBanner = outcome.error ?? "MCP connection test failed for '\(serverName)'."
        }
    }
}
