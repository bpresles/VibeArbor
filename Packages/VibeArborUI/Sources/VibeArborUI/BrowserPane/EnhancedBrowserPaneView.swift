import Foundation
import SwiftUI
import VibeArborContracts
import VibeArborCore
import WebKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Snapshot of an `EnhancedBrowserPaneView`'s URL, LAN toggle, and Mini-DevTools state across workspace switches.
public struct BrowserPaneSavedState: Sendable {
    public var workspaceID: UUID
    public var lastRequestedURLString: String
    public var urlInput: String
    public var activeURL: URL
    public var allowLAN: Bool
    public var isDevToolsExpanded: Bool
    public var selectedDevToolsTabRawValue: String
    public var consoleFilterRawValue: String
    public var selectedViewportRawValue: String

    public init(
        workspaceID: UUID,
        lastRequestedURLString: String,
        urlInput: String,
        activeURL: URL,
        allowLAN: Bool,
        isDevToolsExpanded: Bool,
        selectedDevToolsTabRawValue: String,
        consoleFilterRawValue: String,
        selectedViewportRawValue: String
    ) {
        self.workspaceID = workspaceID
        self.lastRequestedURLString = lastRequestedURLString
        self.urlInput = urlInput
        self.activeURL = activeURL
        self.allowLAN = allowLAN
        self.isDevToolsExpanded = isDevToolsExpanded
        self.selectedDevToolsTabRawValue = selectedDevToolsTabRawValue
        self.consoleFilterRawValue = consoleFilterRawValue
        self.selectedViewportRawValue = selectedViewportRawValue
    }
}

/// Composite key uniquely identifying a browser pane within a specific workspace.
public struct BrowserPaneStateKey: Hashable, Sendable {
    public let paneID: UUID
    public let workspaceID: UUID

    public init(paneID: UUID, workspaceID: UUID) {
        self.paneID = paneID
        self.workspaceID = workspaceID
    }
}

/// Retains `EnhancedBrowserPaneView` state and live `WKWebView` sessions per pane and workspace across workspace switches and tab reparenting.
@MainActor
public final class BrowserPaneStateStore {
    private var states: [BrowserPaneStateKey: BrowserPaneSavedState] = [:]
    private var cachedSessions: [BrowserPaneStateKey: CachedBrowserSession] = [:]
    private var activeRegisteredKeys: Set<BrowserPaneStateKey> = []
    private var prunedKeys: Set<BrowserPaneStateKey> = []

    public init() {}

    public func state(for paneID: UUID, workspaceID: UUID) -> BrowserPaneSavedState? {
        states[BrowserPaneStateKey(paneID: paneID, workspaceID: workspaceID)]
    }

    public func state(for key: BrowserPaneStateKey) -> BrowserPaneSavedState? {
        states[key]
    }

    fileprivate func cachedSession(for key: BrowserPaneStateKey) -> CachedBrowserSession? {
        cachedSessions[key]
    }

    fileprivate func storeCachedSession(_ session: CachedBrowserSession, for key: BrowserPaneStateKey) {
        prunedKeys.remove(key)
        if let previous = cachedSessions[key], previous !== session {
            previous.coordinator.isRetainedInStateStore = false
            previous.coordinator.teardown(webView: previous.webView)
        }
        session.coordinator.isRetainedInStateStore = true
        cachedSessions[key] = session
    }

    public func register(paneID: UUID, workspaceID: UUID) {
        let key = BrowserPaneStateKey(paneID: paneID, workspaceID: workspaceID)
        prunedKeys.remove(key)
        activeRegisteredKeys.insert(key)
    }

    public func save(_ state: BrowserPaneSavedState, for paneID: UUID) {
        let key = BrowserPaneStateKey(paneID: paneID, workspaceID: state.workspaceID)
        prunedKeys.remove(key)
        states[key] = state
    }

    public func saveIfNotPruned(_ state: BrowserPaneSavedState, for paneID: UUID) {
        let key = BrowserPaneStateKey(paneID: paneID, workspaceID: state.workspaceID)
        guard !prunedKeys.contains(key) else { return }
        states[key] = state
    }

    public func prune(keeping activeKeys: Set<BrowserPaneStateKey>) {
        let removed = Set(states.keys)
            .union(activeRegisteredKeys)
            .union(cachedSessions.keys)
            .subtracting(activeKeys)
        for key in removed {
            if let session = cachedSessions.removeValue(forKey: key) {
                session.coordinator.isRetainedInStateStore = false
                session.coordinator.teardown(webView: session.webView)
            }
        }
        prunedKeys.formUnion(removed)
        activeRegisteredKeys.formIntersection(activeKeys)
        states = states.filter { activeKeys.contains($0.key) }
    }

    public func removeAll() {
        for session in cachedSessions.values {
            session.coordinator.isRetainedInStateStore = false
            session.coordinator.teardown(webView: session.webView)
        }
        cachedSessions.removeAll()
        prunedKeys.formUnion(states.keys)
        prunedKeys.formUnion(activeRegisteredKeys)
        activeRegisteredKeys.removeAll()
        states.removeAll()
    }
}

/// Enhanced IDE Browser pane featuring URL policy enforcement, detected-port switcher,
/// LAN 0.0.0.0 exposure toggle, and a collapsible Mini-DevTools drawer (Console, Network, Viewports).
public struct EnhancedBrowserPaneView: View {
    private struct PersistedUIStateKey: Equatable {
        let allowLAN: Bool
        let isDevToolsExpanded: Bool
        let selectedDevToolsTabRawValue: String
        let consoleFilterRawValue: String
        let selectedViewportRawValue: String
    }

    private enum BrowserFocusField: Hashable {
        case urlInput
        case jsEval
    }

    public enum DevToolsTab: String, CaseIterable, Identifiable {
        case console = "Console"
        case network = "Network"
        case viewports = "Viewports"

        public var id: String { rawValue }
    }

    public enum ConsoleFilter: String, CaseIterable, Identifiable {
        case all = "ALL"
        case log = "LOG"
        case warn = "WARN"
        case error = "ERR"

        public var id: String { rawValue }

        func matches(_ level: BrowserConsoleLevel) -> Bool {
            switch self {
            case .all:
                return true
            case .log:
                return level == .log || level == .info
            case .warn:
                return level == .warn
            case .error:
                return level == .error || level == .exception
            }
        }
    }

    private let paneID: UUID
    private let workspaceID: UUID
    private let title: String
    private let requestedURLString: String
    private let detectedPorts: [PortConfig]
    private let isFocused: Bool
    private let browserBridge: BrowserBridge
    private let stateStore: BrowserPaneStateStore?
    private let onAllowLANChanged: @MainActor (Bool) -> Void
    private let devServerStatus: DevServerStatus?
    private let onToggleDevServerLAN: (@Sendable (Bool) -> Void)?
    private let onStopDevServer: (@Sendable () -> Void)?
    private let onReloadDevServer: (@Sendable () -> Void)?

    @State private var urlInput: String
    @State private var activeURL: URL
    @State private var currentLoadedURL: URL?
    @State private var navigationRequestID: Int = 0
    @State private var reloadToken: Int = 0
    @State private var allowLAN: Bool
    @State private var currentLANAddress: String? = LocalNetworkAddressResolver.currentIPv4Address()

    @State private var canGoBack: Bool = false
    @State private var canGoForward: Bool = false
    @State private var isLoading: Bool = false
    @State private var statusErrorMessage: String?

    @State private var isDevToolsExpanded: Bool = false
    @State private var selectedDevToolsTab: DevToolsTab = .console
    @State private var consoleFilter: ConsoleFilter = .all
    @State private var jsEvalInput: String = ""
    @State private var isEvaluatingJS: Bool = false
    @State private var expandedNetworkEntryIDs: Set<UUID> = []
    @State private var selectedViewport: ResponsiveViewportPreset = .auto
    @State private var navigationHandle = WebViewNavigationHandle()
    @FocusState private var focusedField: BrowserFocusField?

    public init(
        paneID: UUID = UUID(),
        workspaceID: UUID,
        title: String = "Browser",
        initialURLString: String = "http://127.0.0.1:3000",
        detectedPorts: [PortConfig] = [],
        allowLAN: Bool = false,
        isFocused: Bool = true,
        browserBridge: BrowserBridge,
        stateStore: BrowserPaneStateStore? = nil,
        onAllowLANChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        devServerStatus: DevServerStatus? = nil,
        onToggleDevServerLAN: (@Sendable (Bool) -> Void)? = nil,
        onStopDevServer: (@Sendable () -> Void)? = nil,
        onReloadDevServer: (@Sendable () -> Void)? = nil
    ) {
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.title = title
        self.requestedURLString = initialURLString
        self.detectedPorts = detectedPorts
        self.isFocused = isFocused
        self.browserBridge = browserBridge
        self.stateStore = stateStore
        self.onAllowLANChanged = onAllowLANChanged
        self.devServerStatus = devServerStatus
        self.onToggleDevServerLAN = onToggleDevServerLAN
        self.onStopDevServer = onStopDevServer
        self.onReloadDevServer = onReloadDevServer

        let resolvedInitial = (try? BrowserURLPolicy.validateAndNormalize(initialURLString))
            ?? URL(string: "about:blank")!
        let defaultAllowLAN = allowLAN || (devServerStatus?.running == true && devServerStatus?.allowLAN == true)

        if let saved = stateStore?.state(for: paneID, workspaceID: workspaceID) {
            let resolvedAllowLAN = saved.allowLAN || (devServerStatus?.running == true && devServerStatus?.allowLAN == true)
            self._allowLAN = State(initialValue: resolvedAllowLAN)
            self._isDevToolsExpanded = State(initialValue: saved.isDevToolsExpanded)
            self._selectedDevToolsTab = State(
                initialValue: DevToolsTab(rawValue: saved.selectedDevToolsTabRawValue) ?? .console
            )
            self._consoleFilter = State(
                initialValue: ConsoleFilter(rawValue: saved.consoleFilterRawValue) ?? .all
            )
            self._selectedViewport = State(
                initialValue: ResponsiveViewportPreset(rawValue: saved.selectedViewportRawValue) ?? .auto
            )
            if saved.lastRequestedURLString == initialURLString {
                self._urlInput = State(initialValue: saved.urlInput)
                self._activeURL = State(initialValue: saved.activeURL)
                self._currentLoadedURL = State(initialValue: saved.activeURL)
            } else {
                self._urlInput = State(initialValue: resolvedInitial.absoluteString)
                self._activeURL = State(initialValue: resolvedInitial)
                self._currentLoadedURL = State(initialValue: resolvedInitial)
            }
        } else {
            self._urlInput = State(initialValue: resolvedInitial.absoluteString)
            self._activeURL = State(initialValue: resolvedInitial)
            self._currentLoadedURL = State(initialValue: resolvedInitial)
            self._allowLAN = State(initialValue: defaultAllowLAN)
        }
    }

    private var persistedUIStateKey: PersistedUIStateKey {
        PersistedUIStateKey(
            allowLAN: allowLAN,
            isDevToolsExpanded: isDevToolsExpanded,
            selectedDevToolsTabRawValue: selectedDevToolsTab.rawValue,
            consoleFilterRawValue: consoleFilter.rawValue,
            selectedViewportRawValue: selectedViewport.rawValue
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            browserToolbar
            if let devServerStatus, devServerStatus.running {
                devServerStatusPillBar(devServerStatus)
            }
            if allowLAN {
                lanWarningBanner
            }
            if let statusErrorMessage {
                errorBanner(statusErrorMessage)
            }
            Divider()
            webViewportCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if isDevToolsExpanded {
                Divider()
                devToolsDrawer
                    .frame(height: 240)
            }
        }
        .background(Self.primaryBackground)
        .onAppear {
            stateStore?.register(paneID: paneID, workspaceID: workspaceID)
            let saved = stateStore?.state(for: paneID, workspaceID: workspaceID)
            if saved == nil || saved?.lastRequestedURLString != requestedURLString {
                persistState()
            }
        }
        .onChange(of: isFocused) { _, newValue in
            if !newValue {
                focusedField = nil
            }
        }
        .onChange(of: requestedURLString) { _, newValue in
            guard let validated = try? BrowserURLPolicy.validateAndNormalize(newValue) else { return }
            urlInput = validated.absoluteString
            activeURL = validated
            currentLoadedURL = validated
            statusErrorMessage = nil
            navigationRequestID += 1
            persistState()
        }
        .onChange(of: devServerStatus?.allowLAN) { _, newAllowLAN in
            guard let newAllowLAN, newAllowLAN != allowLAN else { return }
            allowLAN = newAllowLAN
            currentLANAddress = LocalNetworkAddressResolver.currentIPv4Address()
            try? browserBridge.setAllowLAN(workspaceID: workspaceID, paneID: paneID, allowLAN: newAllowLAN)
            onAllowLANChanged(newAllowLAN)
        }
        .onChange(of: persistedUIStateKey) { _, _ in
            persistState()
        }
        .onDisappear {
            persistStateIfNotPruned()
        }
    }

    // MARK: - Top IDE Browser Chrome

    private var browserToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                browserNavigationButtons(spacing: 6)
                urlInputField
                    .frame(minWidth: 160, maxWidth: .infinity)
                browserActionButtons(spacing: 6)
            }
            .padding(.horizontal, 10)

            VStack(spacing: 6) {
                urlInputField
                    .frame(maxWidth: .infinity)
                HStack(spacing: 4) {
                    browserNavigationButtons(spacing: 4)
                    Spacer(minLength: 0)
                    browserActionButtons(spacing: 4)
                }
            }
            .padding(.horizontal, 8)
        }
        .padding(.vertical, 8)
        .background(Self.secondaryBackground)
    }

    private func browserNavigationButtons(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            PaneIconButton(
                systemImage: "chevron.left",
                isDisabled: !canGoBack,
                accessibilityLabel: "Back",
                help: "Back"
            ) {
                navigationHandle.goBack()
            }

            PaneIconButton(
                systemImage: "chevron.right",
                isDisabled: !canGoForward,
                accessibilityLabel: "Forward",
                help: "Forward"
            ) {
                navigationHandle.goForward()
            }

            PaneIconButton(
                systemImage: isLoading ? "xmark" : "arrow.clockwise",
                accessibilityLabel: isLoading ? "Stop Loading" : "Reload",
                accessibilityIdentifier: VibeArborAccessibilityID.Browser.reloadButton,
                help: isLoading ? "Stop / Reload" : "Reload"
            ) {
                statusErrorMessage = nil
                reloadToken &+= 1
            }
        }
        .fixedSize()
    }

    private var urlInputField: some View {
        HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("http://127.0.0.1:3000", text: $urlInput)
                .textFieldStyle(.plain)
                .font(.caption.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .focused($focusedField, equals: .urlInput)
                .accessibilityIdentifier(VibeArborAccessibilityID.Browser.urlField)
                .onSubmit {
                    navigateToInputURL()
                }

            Button {
                navigateToInputURL()
            } label: {
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Go")
            .accessibilityIdentifier(VibeArborAccessibilityID.Browser.goReloadButton)
            .help("Navigate to URL")
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 36)
        .background(Self.primaryBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
    }

    private func browserActionButtons(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            portsMenu
            lanToggleButton
            devToolsToggleButton
        }
        .fixedSize()
    }

    private var portsMenu: some View {
        Menu {
            if detectedPorts.isEmpty {
                Text("No detected ports")
            } else {
                ForEach(detectedPorts, id: \.defaultPort) { port in
                    Button {
                        let target = LocalNetworkAddressResolver.previewURL(
                            port: port.defaultPort,
                            allowLAN: allowLAN
                        )
                        urlInput = target
                        navigateToInputURL()
                    } label: {
                        let labelText = port.label.map { "\($0) (:\(port.defaultPort))" } ?? "Port :\(port.defaultPort)"
                        Label(labelText, systemImage: port.preview ? "star.fill" : "network")
                    }
                }
            }
        } label: {
            PaneIconMenuLabel(systemImage: "point.3.connected.trianglepath.dotted")
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Ports")
        .accessibilityIdentifier(VibeArborAccessibilityID.Browser.portsMenu)
        .help("Detected Workspace Ports")
    }

    private var lanToggleButton: some View {
        PaneIconButton(
            systemImage: allowLAN ? "exclamationmark.shield.fill" : "lock.shield",
            variant: allowLAN ? .warning : .standard,
            accessibilityLabel: allowLAN ? "LAN Exposed" : "Loopback Only",
            accessibilityIdentifier: VibeArborAccessibilityID.Browser.lanToggleButton,
            help: allowLAN
                ? "LAN 0.0.0.0 exposure active (\(currentLANAddress ?? "no active LAN IP")): local servers reachable on your Wi-Fi network."
                : "Loopback only (127.0.0.1). Tap to switch to LAN 0.0.0.0 preview URLs."
        ) {
            allowLAN.toggle()
            currentLANAddress = LocalNetworkAddressResolver.currentIPv4Address()
            try? browserBridge.setAllowLAN(workspaceID: workspaceID, paneID: paneID, allowLAN: allowLAN)
            onAllowLANChanged(allowLAN)
        }
    }

    private var devToolsToggleButton: some View {
        let errorCount = browserBridge.consoleLogs(workspaceID: workspaceID, paneID: paneID)
            .filter { $0.level == .error || $0.level == .exception }
            .count
        return PaneIconBadgeButton(
            systemImage: "wrench.and.screwdriver",
            badgeText: errorCount > 0 ? "\(errorCount)" : nil,
            badgeFill: errorCount > 0 ? .red : nil,
            badgeTextColor: .white,
            variant: isDevToolsExpanded ? .active : .standard,
            accessibilityLabel: errorCount > 0 ? "DevTools, \(errorCount) errors" : "DevTools",
            accessibilityIdentifier: VibeArborAccessibilityID.Browser.devToolsToggleButton,
            help: "Toggle Mini-DevTools"
        ) {
            withAnimation(.easeInOut(duration: 0.15)) {
                isDevToolsExpanded.toggle()
            }
        }
    }

    private func devServerStatusPillBar(_ status: DevServerStatus) -> some View {
        let lanDisplayURL = status.lanURLString
            ?? LocalNetworkAddressResolver.previewURL(
                port: status.port,
                allowLAN: true,
                lanAddress: currentLANAddress ?? "0.0.0.0"
            )

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                Text(":\(status.port)")
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.primary)

                Divider()
                    .frame(height: 12)

                Button {
                    let nextLAN = !status.allowLAN
                    currentLANAddress = LocalNetworkAddressResolver.currentIPv4Address()
                    allowLAN = nextLAN
                    try? browserBridge.setAllowLAN(workspaceID: workspaceID, paneID: paneID, allowLAN: nextLAN)
                    onAllowLANChanged(nextLAN)
                    onToggleDevServerLAN?(nextLAN)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: status.allowLAN ? "wifi" : "lock.shield")
                            .font(.caption2)
                        Text(status.allowLAN ? lanDisplayURL : "LAN Off")
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (status.allowLAN ? Color.orange.opacity(0.16) : Self.tertiaryBackground),
                        in: Capsule()
                    )
                    .foregroundStyle(status.allowLAN ? Color.orange : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(status.allowLAN ? "Disable Dev Server LAN" : "Enable Dev Server LAN")
                .help(status.allowLAN ? "Reachable on LAN at \(lanDisplayURL). Tap to restrict to 127.0.0.1." : "Loopback only. Tap to expose dev server on LAN.")

                Button {
                    statusErrorMessage = nil
                    reloadToken &+= 1
                    onReloadDevServer?()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                        .padding(4)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Reload Dev Server")
                .help("Reload Dev Server")

                Button {
                    onStopDevServer?()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.red.opacity(0.16), in: Circle())
                        .foregroundStyle(.red)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop Dev Server")
                .help("Stop Dev Server")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Self.primaryBackground, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
            )

            if status.hmrClientCount > 0 {
                Text("\(status.hmrClientCount) HMR")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Self.secondaryBackground)
    }

    private var lanWarningBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("LAN 0.0.0.0 active — dev servers bound to 0.0.0.0 are reachable on your local network (\(currentLANAddress ?? "IP unavailable")).")
                .font(.caption2)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.orange.opacity(0.14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Browser.lanWarningBanner)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(2)
            Spacer()
            Button {
                statusErrorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Error")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.red.opacity(0.1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Browser.errorBanner)
    }

    // MARK: - Responsive Viewport Canvas

    @ViewBuilder
    private var webViewportCanvas: some View {
        let webView = EmbeddedBrowserWebView(
            paneID: paneID,
            workspaceID: workspaceID,
            title: title,
            url: activeURL,
            navigationRequestID: navigationRequestID,
            reloadToken: reloadToken,
            allowLAN: allowLAN,
            browserBridge: browserBridge,
            stateStore: stateStore,
            navigationHandle: navigationHandle,
            onNavigationStateChanged: { back, forward, loading, currentURL in
                canGoBack = back
                canGoForward = forward
                isLoading = loading
                if let currentURL {
                    urlInput = currentURL.absoluteString
                    if currentLoadedURL != currentURL {
                        currentLoadedURL = currentURL
                        persistStateIfNotPruned()
                    }
                }
            },
            onNavigationError: { message in
                statusErrorMessage = message
            }
        )

        if let width = selectedViewport.width, let height = selectedViewport.height {
            ScrollView([.horizontal, .vertical]) {
                VStack(spacing: 8) {
                    Text("\(Int(width)) × \(Int(height)) · \(selectedViewport.displayName)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Self.secondaryBackground, in: Capsule())
                        .foregroundStyle(.secondary)

                    webView
                        .frame(width: width, height: height)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Self.tertiaryBackground)
        } else {
            webView
        }
    }

    // MARK: - Mini-DevTools Drawer

    private var devToolsDrawer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("DevTools Tab", selection: $selectedDevToolsTab) {
                    ForEach(DevToolsTab.allCases) { tab in
                        Text(tab.rawValue)
                            .tag(tab)
                            .accessibilityIdentifier(VibeArborAccessibilityID.Browser.devToolsTab(name: tab.rawValue))
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 300)

                Spacer()

                if selectedDevToolsTab == .console {
                    consoleHeaderControls
                } else if selectedDevToolsTab == .network {
                    networkHeaderControls
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Self.secondaryBackground)

            Divider()

            switch selectedDevToolsTab {
            case .console:
                consoleTabBody
            case .network:
                networkTabBody
            case .viewports:
                viewportsTabBody
            }
        }
    }

    private var consoleHeaderControls: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ConsoleFilter.allCases) { filter in
                        Button(filter.rawValue) {
                            consoleFilter = filter
                        }
                        .buttonStyle(.bordered)
                        .tint(consoleFilter == filter ? .accentColor : .secondary)
                        .controlSize(.mini)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)

            Button {
                browserBridge.clearConsoleLogs(paneID: paneID)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize()
            .accessibilityLabel("Clear Console")
            .help("Clear Console")
        }
    }

    private var networkHeaderControls: some View {
        HStack(spacing: 6) {
            let count = browserBridge.networkLogs(workspaceID: workspaceID, paneID: paneID).count
            Text("\(count) requests")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Button {
                browserBridge.clearNetworkLogs(paneID: paneID)
                expandedNetworkEntryIDs.removeAll()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize()
            .accessibilityLabel("Clear Network Log")
            .help("Clear Network Log")
        }
    }

    private var consoleTabBody: some View {
        let entries = browserBridge.consoleLogs(workspaceID: workspaceID, paneID: paneID)
            .filter { consoleFilter.matches($0.level) }

        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if entries.isEmpty {
                        Text("No console entries.")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(10)
                    } else {
                        ForEach(entries) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(entry.level.badgeText)
                                    .font(.caption2.monospaced().weight(.bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Self.consoleColor(for: entry.level).opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                    .foregroundStyle(Self.consoleColor(for: entry.level))

                                Text(entry.message)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(VibeArborAccessibilityID.Browser.consoleOutput)

            Divider()

            HStack(spacing: 6) {
                Text(">")
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(.secondary)
                TextField("Evaluate JavaScript (e.g. document.title)", text: $jsEvalInput)
                    .textFieldStyle(.plain)
                    .font(.caption.monospaced())
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused($focusedField, equals: .jsEval)
                    .accessibilityIdentifier(VibeArborAccessibilityID.Browser.jsEvalField)
                    .onSubmit {
                        runInteractiveEval()
                    }
                Button {
                    runInteractiveEval()
                } label: {
                    if isEvaluatingJS {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text("Run")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(jsEvalInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isEvaluatingJS)
                .accessibilityIdentifier(VibeArborAccessibilityID.Browser.jsEvalRunButton)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Self.secondaryBackground)
        }
    }

    private var networkTabBody: some View {
        let entries = browserBridge.networkLogs(workspaceID: workspaceID, paneID: paneID)

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if entries.isEmpty {
                    Text("No network requests captured yet.")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(10)
                } else {
                    ForEach(entries) { entry in
                        let isExpanded = expandedNetworkEntryIDs.contains(entry.id)
                        VStack(alignment: .leading, spacing: 4) {
                            Button {
                                if isExpanded {
                                    expandedNetworkEntryIDs.remove(entry.id)
                                } else {
                                    expandedNetworkEntryIDs.insert(entry.id)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(Self.networkKindBadge(entry.kind))
                                        .font(.caption2.monospaced().weight(.bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))

                                    Text(entry.method)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(.primary)

                                    if let statusCode = entry.statusCode {
                                        Text("\(statusCode)")
                                            .font(.caption2.monospaced().weight(.bold))
                                            .foregroundStyle(Self.statusColor(for: statusCode))
                                    } else if entry.errorMessage != nil {
                                        Text("ERR")
                                            .font(.caption2.monospaced().weight(.bold))
                                            .foregroundStyle(.red)
                                    }

                                    Text(entry.url)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .foregroundStyle(.primary)

                                    Spacer()

                                    if let durationMs = entry.durationMs {
                                        Text("\(durationMs) ms")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }

                                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)

                            if isExpanded {
                                VStack(alignment: .leading, spacing: 3) {
                                    if let reqPreview = entry.requestBodyPreview, !reqPreview.isEmpty {
                                        Text("Request: \(reqPreview)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                    if let respPreview = entry.responsePreview, !respPreview.isEmpty {
                                        Text("Response: \(respPreview)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.primary)
                                            .textSelection(.enabled)
                                    }
                                    if let err = entry.errorMessage, !err.isEmpty {
                                        Text("Error: \(err)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.red)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(.leading, 8)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        Divider()
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(VibeArborAccessibilityID.Browser.networkList)
    }

    private var viewportsTabBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Viewport Preset", selection: $selectedViewport) {
                ForEach(ResponsiveViewportPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier(VibeArborAccessibilityID.Browser.viewportMenu)

            HStack(spacing: 12) {
                if let width = selectedViewport.width, let height = selectedViewport.height {
                    Label("\(Int(width)) × \(Int(height)) pt", systemImage: "aspectratio")
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                } else {
                    Label("Fluid container sizing (Auto)", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            Spacer()
        }
        .padding(12)
    }

    // MARK: - Actions

    private func navigateToInputURL() {
        do {
            let validated = try BrowserURLPolicy.validateAndNormalize(urlInput)
            statusErrorMessage = nil
            urlInput = validated.absoluteString
            activeURL = validated
            currentLoadedURL = validated
            navigationRequestID &+= 1
            persistState()
        } catch {
            statusErrorMessage = error.localizedDescription
        }
    }

    private func currentSavedState() -> BrowserPaneSavedState {
        BrowserPaneSavedState(
            workspaceID: workspaceID,
            lastRequestedURLString: requestedURLString,
            urlInput: urlInput,
            activeURL: currentLoadedURL ?? activeURL,
            allowLAN: allowLAN,
            isDevToolsExpanded: isDevToolsExpanded,
            selectedDevToolsTabRawValue: selectedDevToolsTab.rawValue,
            consoleFilterRawValue: consoleFilter.rawValue,
            selectedViewportRawValue: selectedViewport.rawValue
        )
    }

    private func persistState() {
        guard let stateStore else { return }
        stateStore.save(currentSavedState(), for: paneID)
    }

    private func persistStateIfNotPruned() {
        guard let stateStore else { return }
        stateStore.saveIfNotPruned(currentSavedState(), for: paneID)
    }

    private func runInteractiveEval() {
        let code = jsEvalInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        jsEvalInput = ""
        isEvaluatingJS = true
        browserBridge.recordConsoleEntry(
            paneID: paneID,
            entry: BrowserConsoleEntry(level: .info, message: "> \(code)")
        )

        Task {
            defer { isEvaluatingJS = false }
            do {
                let output = try await browserBridge.evaluateJS(
                    workspaceID: workspaceID,
                    paneID: paneID,
                    code: code,
                    enforceAutomatedPolicy: false
                )
                let display = output.isEmpty ? "(undefined)" : output
                browserBridge.recordConsoleEntry(
                    paneID: paneID,
                    entry: BrowserConsoleEntry(level: .log, message: "< \(display)")
                )
            } catch {
                browserBridge.recordConsoleEntry(
                    paneID: paneID,
                    entry: BrowserConsoleEntry(level: .error, message: error.localizedDescription)
                )
            }
        }
    }

    // MARK: - Styling Helpers

    private static func consoleColor(for level: BrowserConsoleLevel) -> Color {
        switch level {
        case .log:
            return .secondary
        case .info:
            return .blue
        case .warn:
            return .orange
        case .error, .exception:
            return .red
        }
    }

    private static func networkKindBadge(_ kind: BrowserNetworkKind) -> String {
        switch kind {
        case .fetch:
            return "FETCH"
        case .xhr:
            return "XHR"
        case .websocket:
            return "WS"
        }
    }

    private static func statusColor(for statusCode: Int) -> Color {
        switch statusCode {
        case 200..<300:
            return .green
        case 300..<400:
            return .orange
        case 400..<600:
            return .red
        default:
            return .secondary
        }
    }

    private static var primaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.clear
        #endif
    }

    private static var secondaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.clear
        #endif
    }

    private static var tertiaryBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .tertiarySystemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .underPageBackgroundColor)
        #else
        Color.clear
        #endif
    }
}

// MARK: - WKWebView Handle & Representable

@MainActor
private final class WebViewNavigationHandle {
    weak var webView: WKWebView?

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }
}

@MainActor
fileprivate final class CachedBrowserSession {
    let webView: WKWebView
    let coordinator: BrowserWebCoordinator

    init(webView: WKWebView, coordinator: BrowserWebCoordinator) {
        self.webView = webView
        self.coordinator = coordinator
    }
}

@MainActor
private final class BrowserWebRepresentableCoordinator {
    let ownerID = UUID()
    var sessionCoordinator: BrowserWebCoordinator?
}

#if os(iOS)
private struct EmbeddedBrowserWebView: UIViewRepresentable {
    let paneID: UUID
    let workspaceID: UUID
    let title: String
    let url: URL
    let navigationRequestID: Int
    let reloadToken: Int
    let allowLAN: Bool
    let browserBridge: BrowserBridge
    let stateStore: BrowserPaneStateStore?
    let navigationHandle: WebViewNavigationHandle
    let onNavigationStateChanged: @MainActor (Bool, Bool, Bool, URL?) -> Void
    let onNavigationError: @MainActor (String) -> Void

    func makeCoordinator() -> BrowserWebRepresentableCoordinator {
        BrowserWebRepresentableCoordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        makeWebView(context: context.coordinator)
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        updateWebView(webView, context: context.coordinator)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: BrowserWebRepresentableCoordinator) {
        dismantleWebView(uiView, coordinator: coordinator)
    }
}
#elseif os(macOS)
private struct EmbeddedBrowserWebView: NSViewRepresentable {
    let paneID: UUID
    let workspaceID: UUID
    let title: String
    let url: URL
    let navigationRequestID: Int
    let reloadToken: Int
    let allowLAN: Bool
    let browserBridge: BrowserBridge
    let stateStore: BrowserPaneStateStore?
    let navigationHandle: WebViewNavigationHandle
    let onNavigationStateChanged: @MainActor (Bool, Bool, Bool, URL?) -> Void
    let onNavigationError: @MainActor (String) -> Void

    func makeCoordinator() -> BrowserWebRepresentableCoordinator {
        BrowserWebRepresentableCoordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        makeWebView(context: context.coordinator)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        updateWebView(webView, context: context.coordinator)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: BrowserWebRepresentableCoordinator) {
        dismantleWebView(nsView, coordinator: coordinator)
    }
}
#endif

@MainActor
private extension EmbeddedBrowserWebView {
    func makeWebView(context representableCoordinator: BrowserWebRepresentableCoordinator) -> WKWebView {
        let key = BrowserPaneStateKey(paneID: paneID, workspaceID: workspaceID)
        if let stateStore, let cached = stateStore.cachedSession(for: key) {
            if cached.webView.superview != nil {
                cached.webView.removeFromSuperview()
            }
            let sessionCoordinator = cached.coordinator
            representableCoordinator.sessionCoordinator = sessionCoordinator
            sessionCoordinator.activeOwnerID = representableCoordinator.ownerID
            sessionCoordinator.isRetainedInStateStore = true
            sessionCoordinator.onNavigationStateChanged = onNavigationStateChanged
            sessionCoordinator.onNavigationError = onNavigationError
            navigationHandle.webView = cached.webView
            browserBridge.registerPane(
                paneID: paneID,
                workspaceID: workspaceID,
                title: title,
                currentURL: cached.webView.url?.absoluteString ?? url.absoluteString,
                allowLAN: allowLAN,
                webView: cached.webView,
                registrationToken: sessionCoordinator.registrationToken
            )

            let currentCanGoBack = cached.webView.canGoBack
            let currentCanGoForward = cached.webView.canGoForward
            let currentIsLoading = cached.webView.isLoading
            let currentURL = cached.webView.url
            Task { @MainActor in
                onNavigationStateChanged(currentCanGoBack, currentCanGoForward, currentIsLoading, currentURL)
            }

            let matchesLoaded = sessionCoordinator.lastLoadedURL == url || cached.webView.url == url
            if matchesLoaded {
                sessionCoordinator.lastNavigationRequestID = navigationRequestID
                sessionCoordinator.lastReloadToken = reloadToken
            } else {
                sessionCoordinator.lastLoadedURL = url
                sessionCoordinator.lastNavigationRequestID = navigationRequestID
                sessionCoordinator.lastReloadToken = reloadToken
                browserBridge.updateCurrentURL(paneID: paneID, urlString: url.absoluteString)
                cached.webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            }
            return cached.webView
        }

        let sessionCoordinator = BrowserWebCoordinator(
            paneID: paneID,
            workspaceID: workspaceID,
            browserBridge: browserBridge,
            onNavigationStateChanged: onNavigationStateChanged,
            onNavigationError: onNavigationError
        )
        let webView = sessionCoordinator.makeConfiguredWebView()
        representableCoordinator.sessionCoordinator = sessionCoordinator
        sessionCoordinator.activeOwnerID = representableCoordinator.ownerID
        navigationHandle.webView = webView
        browserBridge.registerPane(
            paneID: paneID,
            workspaceID: workspaceID,
            title: title,
            currentURL: url.absoluteString,
            allowLAN: allowLAN,
            webView: webView,
            registrationToken: sessionCoordinator.registrationToken
        )
        sessionCoordinator.lastLoadedURL = url
        sessionCoordinator.lastNavigationRequestID = navigationRequestID
        sessionCoordinator.lastReloadToken = reloadToken
        if let stateStore {
            stateStore.storeCachedSession(
                CachedBrowserSession(webView: webView, coordinator: sessionCoordinator),
                for: key
            )
        }
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateWebView(_ webView: WKWebView, context representableCoordinator: BrowserWebRepresentableCoordinator) {
        guard let sessionCoordinator = representableCoordinator.sessionCoordinator else { return }
        sessionCoordinator.activeOwnerID = representableCoordinator.ownerID
        navigationHandle.webView = webView
        sessionCoordinator.onNavigationStateChanged = onNavigationStateChanged
        sessionCoordinator.onNavigationError = onNavigationError

        if sessionCoordinator.lastNavigationRequestID != navigationRequestID || sessionCoordinator.lastLoadedURL != url {
            sessionCoordinator.lastLoadedURL = url
            sessionCoordinator.lastNavigationRequestID = navigationRequestID
            sessionCoordinator.lastReloadToken = reloadToken
            browserBridge.updateCurrentURL(paneID: paneID, urlString: url.absoluteString)
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        } else if sessionCoordinator.lastReloadToken != reloadToken {
            sessionCoordinator.lastReloadToken = reloadToken
            webView.reloadFromOrigin()
        }
    }

    static func dismantleWebView(_ webView: WKWebView, coordinator representableCoordinator: BrowserWebRepresentableCoordinator) {
        guard let sessionCoordinator = representableCoordinator.sessionCoordinator else { return }
        representableCoordinator.sessionCoordinator = nil
        if sessionCoordinator.isRetainedInStateStore {
            if sessionCoordinator.activeOwnerID == representableCoordinator.ownerID {
                sessionCoordinator.onNavigationStateChanged = { _, _, _, _ in }
                sessionCoordinator.onNavigationError = { _ in }
                sessionCoordinator.activeOwnerID = nil
            }
        } else {
            sessionCoordinator.teardown(webView: webView)
        }
    }
}

@MainActor
fileprivate final class BrowserWebCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let consoleHandlerName = "vaConsole"
    static let networkHandlerName = "vaNetwork"

    let paneID: UUID
    let workspaceID: UUID
    let browserBridge: BrowserBridge
    let registrationToken = UUID()
    var activeOwnerID: UUID?
    var isRetainedInStateStore = false
    private var isTornDown = false
    var onNavigationStateChanged: @MainActor (Bool, Bool, Bool, URL?) -> Void
    var onNavigationError: @MainActor (String) -> Void
    var lastLoadedURL: URL?
    var lastNavigationRequestID: Int = 0
    var lastReloadToken: Int = 0

    init(
        paneID: UUID,
        workspaceID: UUID,
        browserBridge: BrowserBridge,
        onNavigationStateChanged: @escaping @MainActor (Bool, Bool, Bool, URL?) -> Void,
        onNavigationError: @escaping @MainActor (String) -> Void
    ) {
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.browserBridge = browserBridge
        self.onNavigationStateChanged = onNavigationStateChanged
        self.onNavigationError = onNavigationError
    }

    func makeConfiguredWebView() -> WKWebView {
        let contentController = WKUserContentController()
        let script = WKUserScript(
            source: Self.devToolsHookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(script)

        let weakProxy = WeakBrowserScriptMessageHandler(delegate: self)
        contentController.add(weakProxy, name: Self.consoleHandlerName)
        contentController.add(weakProxy, name: Self.networkHandlerName)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = contentController
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.accessibilityIdentifier = VibeArborAccessibilityID.Browser.webView
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }

    func teardown(webView: WKWebView) {
        guard !isTornDown else { return }
        isTornDown = true
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.networkHandlerName)
        webView.navigationDelegate = nil
        onNavigationStateChanged = { _, _, _, _ in }
        onNavigationError = { _ in }
        browserBridge.unregisterPane(paneID: paneID, registrationToken: registrationToken)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if message.name == Self.consoleHandlerName {
            handleConsoleMessage(message.body)
        } else if message.name == Self.networkHandlerName {
            handleNetworkMessage(message.body)
        }
    }

    private func handleConsoleMessage(_ body: Any) {
        if let payload = body as? [String: Any],
           let rawLevel = payload["level"] as? String,
           let text = payload["message"] as? String
        {
            let level = BrowserConsoleLevel(rawValue: rawLevel) ?? .log
            browserBridge.recordConsoleEntry(
                paneID: paneID,
                entry: BrowserConsoleEntry(level: level, message: text)
            )
        } else {
            browserBridge.recordConsoleEntry(
                paneID: paneID,
                entry: BrowserConsoleEntry(level: .log, message: String(describing: body))
            )
        }
    }

    private func handleNetworkMessage(_ body: Any) {
        guard let payload = body as? [String: Any] else { return }
        let rawKind = payload["kind"] as? String ?? "fetch"
        let kind = BrowserNetworkKind(rawValue: rawKind) ?? .fetch
        let method = payload["method"] as? String ?? "GET"
        let url = payload["url"] as? String ?? ""
        let statusCode = (payload["statusCode"] as? NSNumber)?.intValue
        let durationMs = (payload["durationMs"] as? NSNumber)?.intValue
        let requestBodyPreview = payload["requestBodyPreview"] as? String
        let responsePreview = payload["responsePreview"] as? String
        let errorMessage = payload["errorMessage"] as? String

        browserBridge.recordNetworkEntry(
            paneID: paneID,
            entry: BrowserNetworkEntry(
                kind: kind,
                method: method,
                url: url,
                statusCode: statusCode,
                durationMs: durationMs,
                requestBodyPreview: requestBodyPreview,
                responsePreview: responsePreview,
                errorMessage: errorMessage
            )
        )
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let rawURL = navigationAction.request.url?.absoluteString else {
            browserBridge.notifyNavigationFailed(paneID: paneID, errorMessage: "Blocked navigation to empty URL.")
            decisionHandler(.cancel)
            return
        }
        do {
            _ = try BrowserURLPolicy.validateAndNormalize(rawURL)
            decisionHandler(.allow)
        } catch {
            let message = "Blocked navigation to '\(rawURL)': \(error.localizedDescription)"
            browserBridge.notifyNavigationFailed(paneID: paneID, errorMessage: message)
            onNavigationError(message)
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        onNavigationStateChanged(webView.canGoBack, webView.canGoForward, true, webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let finishedURL = webView.url {
            lastLoadedURL = finishedURL
        }
        browserBridge.notifyNavigationFinished(paneID: paneID, urlString: webView.url?.absoluteString)
        onNavigationStateChanged(webView.canGoBack, webView.canGoForward, false, webView.url)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        browserBridge.notifyNavigationFailed(paneID: paneID, errorMessage: error.localizedDescription)
        onNavigationStateChanged(webView.canGoBack, webView.canGoForward, false, webView.url)
        onNavigationError(error.localizedDescription)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        onNavigationStateChanged(webView.canGoBack, webView.canGoForward, false, webView.url)
        let nsError = error as NSError
        if (nsError.domain == "WebKitErrorDomain" && nsError.code == 102)
            || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
            return
        }
        browserBridge.notifyNavigationFailed(paneID: paneID, errorMessage: error.localizedDescription)
        onNavigationError(error.localizedDescription)
    }

    // MARK: - Document-Start Injection Script

    private static let devToolsHookScript = """
    (function() {
      if (window.__vaDevToolsHookInstalled) { return; }
      window.__vaDevToolsHookInstalled = true;

      function formatArg(arg) {
        if (typeof arg === 'string') { return arg; }
        if (arg instanceof Error) { return arg.stack || (arg.name + ': ' + arg.message); }
        try { return JSON.stringify(arg); } catch (_) { return String(arg); }
      }

      function previewSlice(value) {
        if (value === null || value === undefined) { return null; }
        var text = typeof value === 'string' ? value : formatArg(value);
        return text.length > 512 ? text.slice(0, 512) + '…' : text;
      }

      function emitConsole(level, args) {
        try {
          var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vaConsole;
          if (!handler) { return; }
          var text = Array.prototype.slice.call(args).map(formatArg).join(' ');
          handler.postMessage({ level: level, message: text });
        } catch (_) {}
      }

      function emitNetwork(entry) {
        try {
          var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vaNetwork;
          if (!handler) { return; }
          handler.postMessage(entry);
        } catch (_) {}
      }

      ['log', 'info', 'warn', 'error'].forEach(function(level) {
        var original = console[level];
        console[level] = function() {
          emitConsole(level, arguments);
          if (typeof original === 'function') {
            return original.apply(console, arguments);
          }
        };
      });

      window.addEventListener('error', function(event) {
        var location = event.filename ? (' (' + event.filename + ':' + event.lineno + ':' + event.colno + ')') : '';
        emitConsole('exception', [(event.message || 'Unhandled error') + location]);
      });

      window.addEventListener('unhandledrejection', function(event) {
        emitConsole('exception', ['Unhandled rejection:', event.reason]);
      });

      if (typeof window.fetch === 'function') {
        var originalFetch = window.fetch;
        window.fetch = function(input, init) {
          var startedAt = Date.now();
          var method = (init && init.method) ? String(init.method).toUpperCase() : ((input && input.method) ? String(input.method).toUpperCase() : 'GET');
          var url = (typeof input === 'string') ? input : ((input && input.url) ? String(input.url) : String(input));
          var reqPreview = init && init.body ? previewSlice(init.body) : null;

          return originalFetch.apply(this, arguments).then(function(response) {
            var duration = Date.now() - startedAt;
            var statusCode = response ? response.status : null;
            try {
              var cloned = response.clone();
              cloned.text().then(function(text) {
                emitNetwork({
                  kind: 'fetch',
                  method: method,
                  url: url,
                  statusCode: statusCode,
                  durationMs: duration,
                  requestBodyPreview: reqPreview,
                  responsePreview: previewSlice(text),
                  errorMessage: null
                });
              }).catch(function() {
                emitNetwork({
                  kind: 'fetch',
                  method: method,
                  url: url,
                  statusCode: statusCode,
                  durationMs: duration,
                  requestBodyPreview: reqPreview,
                  responsePreview: null,
                  errorMessage: null
                });
              });
            } catch (_) {
              emitNetwork({
                kind: 'fetch',
                method: method,
                url: url,
                statusCode: statusCode,
                durationMs: duration,
                requestBodyPreview: reqPreview,
                responsePreview: null,
                errorMessage: null
              });
            }
            return response;
          }).catch(function(err) {
            emitNetwork({
              kind: 'fetch',
              method: method,
              url: url,
              statusCode: null,
              durationMs: Date.now() - startedAt,
              requestBodyPreview: reqPreview,
              responsePreview: null,
              errorMessage: err ? (err.message || String(err)) : 'Fetch failed'
            });
            throw err;
          });
        };
      }

      if (typeof XMLHttpRequest !== 'undefined') {
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;

        XMLHttpRequest.prototype.open = function(method, url) {
          this.__vaMethod = method ? String(method).toUpperCase() : 'GET';
          this.__vaURL = url ? String(url) : '';
          return origOpen.apply(this, arguments);
        };

        XMLHttpRequest.prototype.send = function(body) {
          var xhr = this;
          var startedAt = Date.now();
          var method = xhr.__vaMethod || 'GET';
          var url = xhr.__vaURL || '';
          var reqPreview = body ? previewSlice(body) : null;
          var logged = false;

          function finalize(errorMessage) {
            if (logged) { return; }
            logged = true;
            var respPreview = null;
            try {
              if (xhr.responseType === '' || xhr.responseType === 'text') {
                respPreview = previewSlice(xhr.responseText);
              }
            } catch (_) {}
            emitNetwork({
              kind: 'xhr',
              method: method,
              url: url,
              statusCode: xhr.status || null,
              durationMs: Date.now() - startedAt,
              requestBodyPreview: reqPreview,
              responsePreview: respPreview,
              errorMessage: errorMessage || null
            });
          }

          xhr.addEventListener('loadend', function() {
            finalize(xhr.status === 0 ? 'Network error' : null);
          });
          xhr.addEventListener('error', function() {
            finalize('XHR request error');
          });
          return origSend.apply(this, arguments);
        };
      }

      if (typeof window.WebSocket === 'function') {
        var OriginalWebSocket = window.WebSocket;
        function WrappedWebSocket(url, protocols) {
          var ws = (protocols !== undefined)
            ? new OriginalWebSocket(url, protocols)
            : new OriginalWebSocket(url);
          var startedAt = Date.now();
          var urlString = String(url);

          ws.addEventListener('open', function() {
            emitNetwork({
              kind: 'websocket',
              method: 'WS',
              url: urlString,
              statusCode: 101,
              durationMs: Date.now() - startedAt,
              requestBodyPreview: null,
              responsePreview: 'WebSocket connected',
              errorMessage: null
            });
          });

          ws.addEventListener('error', function() {
            emitNetwork({
              kind: 'websocket',
              method: 'WS',
              url: urlString,
              statusCode: null,
              durationMs: Date.now() - startedAt,
              requestBodyPreview: null,
              responsePreview: null,
              errorMessage: 'WebSocket error'
            });
          });

          ws.addEventListener('close', function(event) {
            emitNetwork({
              kind: 'websocket',
              method: 'WS',
              url: urlString,
              statusCode: event && typeof event.code === 'number' ? event.code : null,
              durationMs: Date.now() - startedAt,
              requestBodyPreview: null,
              responsePreview: 'WebSocket closed',
              errorMessage: null
            });
          });

          return ws;
        }
        WrappedWebSocket.prototype = OriginalWebSocket.prototype;
        WrappedWebSocket.CONNECTING = OriginalWebSocket.CONNECTING;
        WrappedWebSocket.OPEN = OriginalWebSocket.OPEN;
        WrappedWebSocket.CLOSING = OriginalWebSocket.CLOSING;
        WrappedWebSocket.CLOSED = OriginalWebSocket.CLOSED;
        window.WebSocket = WrappedWebSocket;
      }
    })();
    """
}

/// Prevents `WKUserContentController` from strongly retaining `BrowserWebCoordinator`.
@MainActor
private final class WeakBrowserScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
