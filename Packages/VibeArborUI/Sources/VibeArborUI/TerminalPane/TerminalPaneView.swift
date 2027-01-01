#if os(iOS)
import Foundation
import SwiftTerm
import SwiftUI
import UIKit
import VibeArborContracts
import VibeArborCore

/// Bridges a SwiftTerm `TerminalPaneView` to the live `oh-my-pi` TUI runtime (`OmpWebKitHost`).
@MainActor
public final class TerminalTUIBridge {
    public let isDedicatedTUI: Bool
    public let start: @MainActor (_ cols: Int, _ rows: Int, _ dark: Bool, _ approvalModeOverride: OmpApprovalMode?, _ onOutput: @escaping @MainActor (String) -> Void, _ onExit: @escaping @MainActor () -> Void) async -> Bool
    public let sendRawInput: @MainActor (_ data: String) -> Void
    public let resize: @MainActor (_ cols: Int, _ rows: Int) -> Void
    public let setDark: @MainActor (_ dark: Bool) -> Void
    public let stop: @MainActor () -> Void

    public init(
        isDedicatedTUI: Bool = false,
        start: @escaping @MainActor (_ cols: Int, _ rows: Int, _ dark: Bool, _ approvalModeOverride: OmpApprovalMode?, _ onOutput: @escaping @MainActor (String) -> Void, _ onExit: @escaping @MainActor () -> Void) async -> Bool,
        sendRawInput: @escaping @MainActor (_ data: String) -> Void,
        resize: @escaping @MainActor (_ cols: Int, _ rows: Int) -> Void,
        setDark: @escaping @MainActor (_ dark: Bool) -> Void = { _ in },
        stop: @escaping @MainActor () -> Void
    ) {
        self.isDedicatedTUI = isDedicatedTUI
        self.start = start
        self.sendRawInput = sendRawInput
        self.resize = resize
        self.setDark = setDark
        self.stop = stop
    }
}

/// Retains live SwiftTerm views and coordinators across workspace/tab switches so
/// terminal scrollback, `cwd`, and command history stay preserved until panes are closed.
@MainActor
public final class TerminalSessionStore {
    private var sessions: [String: CachedTerminalSession] = [:]

    public init() {}

    fileprivate func session(
        forKey key: String,
        create: () -> CachedTerminalSession
    ) -> (session: CachedTerminalSession, isReattached: Bool) {
        if let existing = sessions[key] {
            return (existing, true)
        }
        let created = create()
        sessions[key] = created
        return (created, false)
    }

    public func prune(keeping activeKeys: Set<String>) {
        let keysToRemove = sessions.keys.filter { !activeKeys.contains($0) }
        for key in keysToRemove {
            if let removed = sessions.removeValue(forKey: key) {
                disposeSession(removed)
            }
        }
    }

    public func disposeSessions(withPrefix prefix: String) {
        let keysToRemove = sessions.keys.filter { $0.hasPrefix(prefix) }
        for key in keysToRemove {
            if let removed = sessions.removeValue(forKey: key) {
                disposeSession(removed)
            }
        }
    }

    public func exitTUIPassthroughSessions() {
        for session in sessions.values {
            session.coordinator.exitTUIPassthroughIfActive()
        }
    }

    public func disposeAll() {
        let all = Array(sessions.values)
        sessions.removeAll()
        for session in all {
            disposeSession(session)
        }
    }

    private func disposeSession(_ session: CachedTerminalSession) {
        session.coordinator.cancelAllTasks()
        session.terminalView.terminalDelegate = nil
        session.terminalView.removeFromSuperview()
        SwiftTermRepresentable.closeWhenMetalIsIdle(session.terminalView)
    }
}

@MainActor
fileprivate final class CachedTerminalSession {
    let terminalView: TerminalHostView
    let coordinator: SwiftTermRepresentable.SessionCoordinator

    init(terminalView: TerminalHostView, coordinator: SwiftTermRepresentable.SessionCoordinator) {
        self.terminalView = terminalView
        self.coordinator = coordinator
    }
}

/// Interactive SwiftTerm terminal pane paired with a native iPadOS keyboard accessory bar.
public struct TerminalPaneView: View {
    private let title: String
    private let initialCwd: String
    private let shellBridge: ShellRuntimeBridge
    private let tuiBridge: TerminalTUIBridge?
    private let fontChoice: TerminalFontChoice
    private let fontSize: CGFloat
    private let optionAsMetaKey: Bool
    private let isFocused: Bool
    private let initialCommand: String?
    private let sessionKey: String?
    private let sessionStore: TerminalSessionStore?
    private let onInitialCommandConsumed: @MainActor () -> Void
    private let onCwdChanged: @MainActor (String) -> Void
    private let onOpenURL: @MainActor (URL) -> Void
    private let onRequestFocus: (@MainActor () -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var currentCwd: String
    @State private var controlActive: Bool = false
    @State private var optionAsMetaActive: Bool
    @State private var isInTUIPassthrough: Bool = false
    @State private var isInPager: Bool = false
    @State private var dedicatedTUIExited: Bool = false
    @State private var controller = TerminalPaneController()

    public init(
        title: String = "Shell",
        initialCwd: String,
        shellBridge: ShellRuntimeBridge,
        tuiBridge: TerminalTUIBridge? = nil,
        fontChoice: TerminalFontChoice = .hackNerdFont,
        fontSize: CGFloat = 13.5,
        optionAsMetaKey: Bool = false,
        isFocused: Bool = true,
        initialCommand: String? = nil,
        sessionKey: String? = nil,
        sessionStore: TerminalSessionStore? = nil,
        onInitialCommandConsumed: @escaping @MainActor () -> Void = {},
        onCwdChanged: @escaping @MainActor (String) -> Void = { _ in },
        onOpenURL: @escaping @MainActor (URL) -> Void = { _ in },
        onRequestFocus: (@MainActor () -> Void)? = nil
    ) {
        self.title = title
        self.initialCwd = initialCwd
        self.shellBridge = shellBridge
        self.tuiBridge = tuiBridge
        self.fontChoice = fontChoice
        self.fontSize = fontSize
        self.optionAsMetaKey = optionAsMetaKey
        self.isFocused = isFocused
        self.initialCommand = initialCommand
        self.sessionKey = sessionKey
        self.sessionStore = sessionStore
        self.onInitialCommandConsumed = onInitialCommandConsumed
        self.onCwdChanged = onCwdChanged
        self.onOpenURL = onOpenURL
        self.onRequestFocus = onRequestFocus
        self._currentCwd = State(initialValue: initialCwd)
        self._optionAsMetaActive = State(initialValue: optionAsMetaKey)
    }

    public var body: some View {
        VStack(spacing: 0) {
            terminalHeader
            Divider()
            SwiftTermRepresentable(
                initialCwd: initialCwd,
                shellBridge: shellBridge,
                tuiBridge: tuiBridge,
                controller: controller,
                colorScheme: colorScheme,
                fontChoice: fontChoice,
                fontSize: fontSize,
                optionAsMetaKey: optionAsMetaKey,
                isFocused: isFocused,
                initialCommand: initialCommand,
                sessionKey: sessionKey,
                sessionStore: sessionStore,
                onInitialCommandConsumed: onInitialCommandConsumed,
                onCwdChanged: { updatedCwd in
                    currentCwd = updatedCwd
                    onCwdChanged(updatedCwd)
                },
                onControlStateChanged: { active in
                    if controlActive != active {
                        controlActive = active
                    }
                },
                onOptionAsMetaKeyChanged: { active in
                    if optionAsMetaActive != active {
                        optionAsMetaActive = active
                    }
                },
                onTUIPassthroughChanged: { active in
                    if isInTUIPassthrough != active {
                        isInTUIPassthrough = active
                    }
                },
                onPagerStateChanged: { active in
                    if isInPager != active {
                        isInPager = active
                    }
                },
                onDedicatedTUIExitedChanged: { exited in
                    if dedicatedTUIExited != exited {
                        dedicatedTUIExited = exited
                    }
                },
                onOpenURL: onOpenURL,
                onRequestFocus: onRequestFocus
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(colorScheme == .dark ? SwiftUI.Color(red: 0.04, green: 0.05, blue: 0.07) : SwiftUI.Color.white)

            Divider()
            keyboardAccessoryBar
        }
        .background(colorScheme == .dark ? SwiftUI.Color(red: 0.04, green: 0.05, blue: 0.07) : SwiftUI.Color(.systemBackground))
    }

    private var terminalHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal.fill")
                .foregroundStyle(.secondary)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(currentCwd)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .accessibilityIdentifier(VibeArborAccessibilityID.Terminal.cwdLabel)
            Spacer()
            if tuiBridge?.isDedicatedTUI == true {
                Text("oh-my-pi TUI")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(SwiftUI.Color.accentColor)
                    .background(SwiftUI.Color.accentColor.opacity(0.14), in: Capsule())
                    .fixedSize()

                if dedicatedTUIExited {
                    PaneIconButton(
                        systemImage: "arrow.clockwise",
                        variant: .active,
                        isSelected: false,
                        accessibilityLabel: "Restart oh-my-pi TUI",
                        accessibilityIdentifier: VibeArborAccessibilityID.Terminal.restartOmpButton,
                        help: "Restart oh-my-pi TUI"
                    ) {
                        controller.restartDedicatedTUI()
                    }
                }
            } else if isInTUIPassthrough {
                Text("oh-my-pi TUI · /exit or Ctrl+D")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(SwiftUI.Color.accentColor)
                    .background(SwiftUI.Color.accentColor.opacity(0.14), in: Capsule())
                    .fixedSize()
            } else if isInPager {
                HStack(spacing: 6) {
                    Text("Pager · q to quit")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(SwiftUI.Color.accentColor)
                        .background(SwiftUI.Color.accentColor.opacity(0.14), in: Capsule())
                        .fixedSize()
                    PaneIconButton(
                        systemImage: "xmark",
                        accessibilityLabel: "Quit Pager",
                        help: "Quit Pager (q)"
                    ) {
                        controller.quitPager()
                    }
                }
            } else {
                PaneIconButton(
                    systemImage: "trash",
                    accessibilityLabel: "Clear Terminal",
                    accessibilityIdentifier: VibeArborAccessibilityID.Terminal.clearButton,
                    help: "Clear Terminal (Ctrl+L)"
                ) {
                    controller.sendBytes([0x0C]) // Ctrl+L clear
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(SwiftUI.Color(.secondarySystemBackground))
    }

    private var keyboardAccessoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if isInPager {
                    pagerAccessoryKeys
                } else {
                    shellAccessoryKeys
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(SwiftUI.Color(.secondarySystemBackground))
    }

    @ViewBuilder
    private var pagerAccessoryKeys: some View {
        AccessoryKeyButton(label: "q", tint: .red) { controller.sendText("q") }
        AccessoryKeyButton(label: "Esc") { controller.sendBytes([0x1B]) }
        AccessoryKeyButton(label: "Space") { controller.sendText(" ") }
        AccessoryKeyButton(label: "b") { controller.sendText("b") }

        Divider()
            .frame(height: 18)

        AccessoryKeyButton(systemImage: "arrow.up") { controller.sendBytes([0x1B, 0x5B, 0x41]) }
        AccessoryKeyButton(systemImage: "arrow.down") { controller.sendBytes([0x1B, 0x5B, 0x42]) }
        AccessoryKeyButton(systemImage: "arrow.left") { controller.sendBytes([0x1B, 0x5B, 0x44]) }
        AccessoryKeyButton(systemImage: "arrow.right") { controller.sendBytes([0x1B, 0x5B, 0x43]) }

        Divider()
            .frame(height: 18)

        AccessoryKeyButton(label: "g") { controller.sendText("g") }
        AccessoryKeyButton(label: "G") { controller.sendText("G") }
        AccessoryKeyButton(label: "/") { controller.sendText("/") }
        AccessoryKeyButton(label: "n") { controller.sendText("n") }
        AccessoryKeyButton(label: "N") { controller.sendText("N") }
        AccessoryKeyButton(label: "h") { controller.sendText("h") }
    }

    @ViewBuilder
    private var shellAccessoryKeys: some View {
        AccessoryKeyButton(
            label: "Esc",
            accessibilityIdentifier: VibeArborAccessibilityID.Terminal.accessoryEsc
        ) {
            controller.sendBytes([0x1B])
        }
        AccessoryKeyButton(
            label: "Tab",
            accessibilityIdentifier: VibeArborAccessibilityID.Terminal.accessoryTab
        ) {
            controller.sendBytes([0x09])
        }
        AccessoryKeyButton(
            label: "Ctrl",
            isActive: controlActive,
            accessibilityIdentifier: VibeArborAccessibilityID.Terminal.accessoryCtrl
        ) {
            controller.toggleControlModifier()
        }
        AccessoryKeyButton(
            label: "Ctrl+C",
            tint: .red,
            accessibilityIdentifier: VibeArborAccessibilityID.Terminal.accessoryCtrlC
        ) {
            controller.sendBytes([0x03])
        }

        Divider()
            .frame(height: 18)

        AccessoryKeyButton(label: "/") { controller.sendText("/") }
        AccessoryKeyButton(label: "-") { controller.sendText("-") }
        AccessoryKeyButton(label: "|") { controller.sendText("|") }

        Divider()
            .frame(height: 18)

        AccessoryKeyButton(systemImage: "arrow.left") { controller.sendBytes([0x1B, 0x5B, 0x44]) }
        AccessoryKeyButton(systemImage: "arrow.up") { controller.sendBytes([0x1B, 0x5B, 0x41]) }
        AccessoryKeyButton(systemImage: "arrow.down") { controller.sendBytes([0x1B, 0x5B, 0x42]) }
        AccessoryKeyButton(systemImage: "arrow.right") { controller.sendBytes([0x1B, 0x5B, 0x43]) }

        Divider()
            .frame(height: 18)

        AccessoryKeyButton(
            label: "Paste",
            systemImage: "doc.on.clipboard",
            accessibilityIdentifier: VibeArborAccessibilityID.Terminal.accessoryPaste
        ) {
            if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                controller.sendText(pasted)
            }
        }

        Divider()
            .frame(height: 18)

        AccessoryKeyButton(
            label: "⌥ Meta",
            isActive: optionAsMetaActive,
            accessibilityIdentifier: VibeArborAccessibilityID.Terminal.accessoryOptionAsMeta
        ) {
            controller.toggleOptionAsMetaKey()
        }
    }
}

private struct AccessoryKeyButton: View {
    let label: String?
    let systemImage: String?
    var isActive: Bool = false
    var tint: SwiftUI.Color?
    var accessibilityIdentifier: String?
    let action: () -> Void

    init(
        label: String? = nil,
        systemImage: String? = nil,
        isActive: Bool = false,
        tint: SwiftUI.Color? = nil,
        accessibilityIdentifier: String? = nil,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.systemImage = systemImage
        self.isActive = isActive
        self.tint = tint
        self.accessibilityIdentifier = accessibilityIdentifier
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption.weight(.semibold))
                }
                if let label {
                    Text(label)
                        .font(.caption.monospaced().weight(.semibold))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundStyle(isActive ? SwiftUI.Color.white : (tint ?? SwiftUI.Color.primary))
            .background(
                isActive ? SwiftUI.Color.accentColor : SwiftUI.Color(.tertiarySystemBackground),
                in: RoundedRectangle(cornerRadius: 7)
            )
        }
        .buttonStyle(.plain)
        .modifier(OptionalTerminalAccessibilityIDModifier(identifier: accessibilityIdentifier))
    }
}

private struct OptionalTerminalAccessibilityIDModifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier, !identifier.isEmpty {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

@MainActor
private final class TerminalPaneController {
    weak var terminalView: TerminalHostView?
    weak var coordinator: SwiftTermRepresentable.SessionCoordinator?

    func sendText(_ text: String) {
        let bytes = Array(text.utf8)
        sendBytes(bytes)
    }

    func sendBytes(_ bytes: [UInt8]) {
        guard let view = terminalView else { return }
        coordinator?.send(source: view, data: bytes[...])
    }

    func toggleControlModifier() {
        guard let view = terminalView else { return }
        view.controlModifier.toggle()
        coordinator?.notifyControlState(view.controlModifier)
    }

    func toggleOptionAsMetaKey() {
        guard let view = terminalView else { return }
        view.optionAsMetaKey.toggle()
        coordinator?.notifyOptionAsMetaState(view.optionAsMetaKey)
    }

    func restartDedicatedTUI() {
        coordinator?.restartDedicatedTUI()
    }

    func quitPager() {
        coordinator?.quitPager()
    }
}

fileprivate final class TerminalContainerView: UIView {
    weak var attachedTerminalView: TerminalHostView?
}

private struct SwiftTermRepresentable: UIViewRepresentable {
    let initialCwd: String
    let shellBridge: ShellRuntimeBridge
    let tuiBridge: TerminalTUIBridge?
    let controller: TerminalPaneController
    let colorScheme: ColorScheme
    let fontChoice: TerminalFontChoice
    let fontSize: CGFloat
    let optionAsMetaKey: Bool
    let isFocused: Bool
    let initialCommand: String?
    let sessionKey: String?
    let sessionStore: TerminalSessionStore?
    let onInitialCommandConsumed: @MainActor () -> Void
    let onCwdChanged: @MainActor (String) -> Void
    let onControlStateChanged: @MainActor (Bool) -> Void
    let onOptionAsMetaKeyChanged: @MainActor (Bool) -> Void
    let onTUIPassthroughChanged: @MainActor (Bool) -> Void
    let onPagerStateChanged: @MainActor (Bool) -> Void
    let onDedicatedTUIExitedChanged: @MainActor (Bool) -> Void
    let onOpenURL: @MainActor (URL) -> Void
    let onRequestFocus: (@MainActor () -> Void)?

    @MainActor
    final class RepresentableHolder {
        weak var session: CachedTerminalSession?
        var fallbackSession: CachedTerminalSession?
        let hasSessionStore: Bool
        var lastIsFocused: Bool = true
        var onRequestFocus: (@MainActor () -> Void)?

        init(hasSessionStore: Bool, lastIsFocused: Bool = true, onRequestFocus: (@MainActor () -> Void)? = nil) {
            self.hasSessionStore = hasSessionStore
            self.lastIsFocused = lastIsFocused
            self.onRequestFocus = onRequestFocus
        }
    }

    typealias Coordinator = RepresentableHolder

    func makeCoordinator() -> RepresentableHolder {
        RepresentableHolder(
            hasSessionStore: sessionStore != nil && sessionKey != nil,
            lastIsFocused: isFocused,
            onRequestFocus: onRequestFocus
        )
    }

    static func resolveTerminalFont(choice: TerminalFontChoice, size: CGFloat) -> UIFont {
        UIFont(name: choice.postScriptName, size: size)
            ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    private static func embedTerminalView(_ terminalView: TerminalHostView, into container: TerminalContainerView) {
        if terminalView.superview !== container {
            terminalView.removeFromSuperview()
            terminalView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(terminalView)
            NSLayoutConstraint.activate([
                terminalView.topAnchor.constraint(equalTo: container.topAnchor),
                terminalView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                terminalView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                terminalView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
        }
        terminalView.isOpaque = false
        terminalView.backgroundColor = .clear
        if let bgColor = terminalView.layer.backgroundColor {
            container.layer.backgroundColor = bgColor
        }
        container.attachedTerminalView = terminalView
        container.layoutIfNeeded()
        terminalView.setNeedsLayout()
        terminalView.setNeedsDisplay()
    }

    private func makeSession() -> CachedTerminalSession {
        let view = TerminalHostView(frame: .zero)
        view.isDedicatedOmpTUI = (tuiBridge?.isDedicatedTUI == true)
        view.optionAsMetaKey = optionAsMetaKey
        view.inputAccessoryView = nil
        view.linkReporting = .implicit
        view.linkHighlightMode = .hover
        view.touchLinkActivation = .tap
        let coord = SessionCoordinator(
            initialCwd: initialCwd,
            shellBridge: shellBridge,
            tuiBridge: tuiBridge,
            initialCommand: initialCommand,
            optionAsMetaKey: optionAsMetaKey,
            onInitialCommandConsumed: onInitialCommandConsumed,
            onCwdChanged: onCwdChanged,
            onControlStateChanged: onControlStateChanged,
            onOptionAsMetaKeyChanged: onOptionAsMetaKeyChanged,
            onTUIPassthroughChanged: onTUIPassthroughChanged,
            onPagerStateChanged: onPagerStateChanged,
            onDedicatedTUIExitedChanged: onDedicatedTUIExitedChanged,
            onOpenURL: onOpenURL
        )
        view.terminalDelegate = coord
        return CachedTerminalSession(terminalView: view, coordinator: coord)
    }

    func makeUIView(context: Context) -> TerminalContainerView {
        let container = TerminalContainerView(frame: .zero)
        container.backgroundColor = .clear

        let session: CachedTerminalSession
        let isReattached: Bool
        if let sessionStore, let sessionKey {
            let resolved = sessionStore.session(forKey: sessionKey) {
                makeSession()
            }
            session = resolved.session
            isReattached = resolved.isReattached
            context.coordinator.session = session
        } else {
            let created = makeSession()
            session = created
            isReattached = false
            context.coordinator.session = created
            context.coordinator.fallbackSession = created
        }

        let termView = session.terminalView
        let coord = session.coordinator
        termView.isDedicatedOmpTUI = (tuiBridge?.isDedicatedTUI == true)
        termView.terminalDelegate = coord
        context.coordinator.onRequestFocus = onRequestFocus
        termView.onBecomeFirstResponder = { [weak holder = context.coordinator] in
            holder?.onRequestFocus?()
        }
        termView.onOptionAsMetaKeyChanged = { [weak coord] active in
            coord?.notifyOptionAsMetaState(active)
        }
        coord.onInitialCommandConsumed = onInitialCommandConsumed
        coord.onCwdChanged = onCwdChanged
        coord.onControlStateChanged = onControlStateChanged
        coord.onOptionAsMetaKeyChanged = onOptionAsMetaKeyChanged
        coord.onTUIPassthroughChanged = onTUIPassthroughChanged
        coord.onPagerStateChanged = onPagerStateChanged
        coord.onDedicatedTUIExitedChanged = onDedicatedTUIExitedChanged
        coord.onOpenURL = onOpenURL

        if optionAsMetaKey != coord.lastAppliedSettingsOptionAsMetaKey {
            coord.lastAppliedSettingsOptionAsMetaKey = optionAsMetaKey
            termView.optionAsMetaKey = optionAsMetaKey
            Task { @MainActor in
                coord.notifyOptionAsMetaState(optionAsMetaKey)
            }
        }

        coord.applyFontIfNeeded(choice: fontChoice, size: fontSize, to: termView)
        coord.applyTheme(colorScheme: colorScheme, to: termView)
        Self.embedTerminalView(termView, into: container)
        context.coordinator.lastIsFocused = isFocused

        controller.terminalView = termView
        controller.coordinator = coord
        coord.attach(terminalView: termView)

        if isReattached {
            Task { @MainActor in
                coord.syncLiveStateToCallbacks(terminalView: termView)
            }
        }
        return container
    }

    func updateUIView(_ uiView: TerminalContainerView, context: Context) {
        guard let session = context.coordinator.session ?? context.coordinator.fallbackSession else {
            return
        }
        let termView = session.terminalView
        let coord = session.coordinator
        termView.isDedicatedOmpTUI = (tuiBridge?.isDedicatedTUI == true)
        context.coordinator.onRequestFocus = onRequestFocus
        termView.onBecomeFirstResponder = { [weak holder = context.coordinator] in
            holder?.onRequestFocus?()
        }
        termView.onOptionAsMetaKeyChanged = { [weak coord] active in
            coord?.notifyOptionAsMetaState(active)
        }
        coord.onInitialCommandConsumed = onInitialCommandConsumed
        coord.onCwdChanged = onCwdChanged
        coord.onControlStateChanged = onControlStateChanged
        coord.onOptionAsMetaKeyChanged = onOptionAsMetaKeyChanged
        coord.onTUIPassthroughChanged = onTUIPassthroughChanged
        coord.onPagerStateChanged = onPagerStateChanged
        coord.onDedicatedTUIExitedChanged = onDedicatedTUIExitedChanged
        coord.onOpenURL = onOpenURL
        controller.terminalView = termView
        controller.coordinator = coord
        Self.embedTerminalView(termView, into: uiView)
        if optionAsMetaKey != coord.lastAppliedSettingsOptionAsMetaKey {
            coord.lastAppliedSettingsOptionAsMetaKey = optionAsMetaKey
            termView.optionAsMetaKey = optionAsMetaKey
            Task { @MainActor in
                coord.notifyOptionAsMetaState(optionAsMetaKey)
            }
        }
        coord.applyFontIfNeeded(choice: fontChoice, size: fontSize, to: termView)
        coord.applyTheme(colorScheme: colorScheme, to: termView)
        coord.updateCwdIfNeeded(initialCwd, on: termView)
        if context.coordinator.lastIsFocused && !isFocused && termView.isFirstResponder {
            termView.resignFirstResponder()
        }
        context.coordinator.lastIsFocused = isFocused
    }

    static func dismantleUIView(_ uiView: TerminalContainerView, coordinator: RepresentableHolder) {
        if coordinator.hasSessionStore {
            if let termView = coordinator.session?.terminalView ?? uiView.attachedTerminalView,
               termView.superview === uiView
            {
                termView.removeFromSuperview()
            }
            uiView.attachedTerminalView = nil
            return
        }

        if let fallback = coordinator.fallbackSession {
            fallback.coordinator.cancelAllTasks()
            fallback.terminalView.terminalDelegate = nil
            if fallback.terminalView.superview === uiView {
                fallback.terminalView.removeFromSuperview()
            }
            closeWhenMetalIsIdle(fallback.terminalView)
        }
        uiView.attachedTerminalView = nil
    }

    @MainActor
    fileprivate static func closeWhenMetalIsIdle(_ view: TerminalHostView) {
        guard !view.updateUiClosed() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { @MainActor in
            closeWhenMetalIsIdle(view)
        }
    }

    @MainActor
    final class SessionCoordinator: NSObject, TerminalViewDelegate {
        private let shellBridge: ShellRuntimeBridge
        private let tuiBridge: TerminalTUIBridge?
        private let initialCommand: String?
        var onInitialCommandConsumed: @MainActor () -> Void
        var onCwdChanged: @MainActor (String) -> Void
        var onControlStateChanged: @MainActor (Bool) -> Void
        var onOptionAsMetaKeyChanged: @MainActor (Bool) -> Void
        var onTUIPassthroughChanged: @MainActor (Bool) -> Void
        var onPagerStateChanged: @MainActor (Bool) -> Void
        var onDedicatedTUIExitedChanged: @MainActor (Bool) -> Void
        var onOpenURL: @MainActor (URL) -> Void

        var lastAppliedSettingsOptionAsMetaKey: Bool
        private weak var terminalView: TerminalHostView?
        private var currentCwd: String
        private var lastExternalCwd: String
        private var lineBuffer: String = ""
        private var cursorIndex: Int = 0
        private var history: [String] = []
        private var historyCursor: Int?
        private var isEvaluating = false
        private var hasSeededBanner = false
        private var hasExecutedInitialCommand = false
        private var lastAppliedColorScheme: ColorScheme?
        private var lastAppliedFontName: String?
        private var lastAppliedFontSize: CGFloat?
        private var escapeBuffer: [UInt8] = []
        private var pendingUTF8Bytes: [UInt8] = []
        private var bannerTask: Task<Void, Never>?
        private var evalTask: Task<Void, Never>?
        private var interruptTask: Task<Void, Never>?
        private var tuiStartTask: Task<Void, Never>?

        private var isInTUIPassthrough = false
        private var activePager: TerminalPagerEngine?
        private var hasStartedDedicatedTUI = false
        private var isDedicatedTUIActive = false
        private var dedicatedTUIExited = false
        private var dedicatedStartGeneration: Int = 0
        private var lastCols: Int = 80
        private var lastRows: Int = 24

        private var activeGhostSuffix: String = ""
        private var tabCompletionSeed: (line: String, cursor: Int, tokenStart: Int, tokenEnd: Int)?
        private var tabCandidates: [String] = []
        private var tabIndex: Int = -1

        private var isDedicatedTUI: Bool { tuiBridge?.isDedicatedTUI == true }
        private var isForwardingRawTUI: Bool { isDedicatedTUI || isInTUIPassthrough }

        init(
            initialCwd: String,
            shellBridge: ShellRuntimeBridge,
            tuiBridge: TerminalTUIBridge?,
            initialCommand: String?,
            optionAsMetaKey: Bool,
            onInitialCommandConsumed: @escaping @MainActor () -> Void,
            onCwdChanged: @escaping @MainActor (String) -> Void,
            onControlStateChanged: @escaping @MainActor (Bool) -> Void,
            onOptionAsMetaKeyChanged: @escaping @MainActor (Bool) -> Void,
            onTUIPassthroughChanged: @escaping @MainActor (Bool) -> Void,
            onPagerStateChanged: @escaping @MainActor (Bool) -> Void,
            onDedicatedTUIExitedChanged: @escaping @MainActor (Bool) -> Void,
            onOpenURL: @escaping @MainActor (URL) -> Void
        ) {
            self.currentCwd = initialCwd
            self.lastExternalCwd = initialCwd
            self.shellBridge = shellBridge
            self.tuiBridge = tuiBridge
            self.initialCommand = initialCommand
            self.lastAppliedSettingsOptionAsMetaKey = optionAsMetaKey
            self.onInitialCommandConsumed = onInitialCommandConsumed
            self.onCwdChanged = onCwdChanged
            self.onControlStateChanged = onControlStateChanged
            self.onOptionAsMetaKeyChanged = onOptionAsMetaKeyChanged
            self.onTUIPassthroughChanged = onTUIPassthroughChanged
            self.onPagerStateChanged = onPagerStateChanged
            self.onDedicatedTUIExitedChanged = onDedicatedTUIExitedChanged
            self.onOpenURL = onOpenURL
        }

        func applyFontIfNeeded(choice: TerminalFontChoice, size: CGFloat, to view: TerminalHostView) {
            let resolved = SwiftTermRepresentable.resolveTerminalFont(choice: choice, size: size)
            if lastAppliedFontName == resolved.fontName,
               let lastAppliedFontSize,
               abs(lastAppliedFontSize - resolved.pointSize) <= 0.01
            {
                return
            }
            lastAppliedFontName = resolved.fontName
            lastAppliedFontSize = resolved.pointSize
            view.font = resolved
        }

        func applyTheme(colorScheme: ColorScheme, to view: TerminalHostView) {
            guard lastAppliedColorScheme != colorScheme else { return }
            lastAppliedColorScheme = colorScheme

            if isForwardingRawTUI {
                tuiBridge?.setDark(colorScheme == .dark)
            }

            let bg: UIColor
            if colorScheme == .dark {
                bg = UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1.0)
                let fg = UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1.0)
                view.overrideUserInterfaceStyle = .dark
                view.keyboardAppearance = .dark
                view.nativeBackgroundColor = bg
                view.nativeForegroundColor = fg
                view.caretColor = UIColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 1.0)
                view.linkColor = UIColor(red: 0.45, green: 0.80, blue: 1.0, alpha: 1.0)
                view.installColors(Self.darkANSIPalette)
            } else {
                bg = UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
                let fg = UIColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
                view.overrideUserInterfaceStyle = .light
                view.keyboardAppearance = .light
                view.nativeBackgroundColor = bg
                view.nativeForegroundColor = fg
                view.caretColor = UIColor.systemBlue
                view.linkColor = UIColor.systemBlue
                view.installColors(Self.lightANSIPalette)
            }
            // SwiftTerm draws default cells with `context.clear(dirtyRect)` over `layer.backgroundColor`;
            // keeping `isOpaque = false` and `backgroundColor = .clear` avoids black #000000 clearing in Light Mode.
            view.isOpaque = false
            view.backgroundColor = .clear
            view.layer.backgroundColor = bg.cgColor
            view.superview?.backgroundColor = bg
            view.superview?.layer.backgroundColor = bg.cgColor
            view.setNeedsDisplay()
        }

        private static func termColor(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> SwiftTerm.Color {
            SwiftTerm.Color(red: UInt16(r) * 257, green: UInt16(g) * 257, blue: UInt16(b) * 257)
        }

        private static let darkANSIPalette: [SwiftTerm.Color] = [
            termColor(24, 28, 36),     // black
            termColor(255, 107, 107),  // red
            termColor(98, 219, 140),   // green
            termColor(255, 209, 102),  // yellow
            termColor(102, 178, 255),  // blue
            termColor(209, 148, 255),  // magenta
            termColor(86, 218, 245),   // cyan
            termColor(226, 232, 240),  // white
            termColor(100, 116, 139),  // bright black
            termColor(255, 138, 128),  // bright red
            termColor(134, 239, 172),  // bright green
            termColor(254, 240, 138),  // bright yellow
            termColor(147, 197, 253),  // bright blue
            termColor(233, 190, 255),  // bright magenta
            termColor(132, 235, 255),  // bright cyan
            termColor(248, 250, 252),  // bright white
        ]

        private static let lightANSIPalette: [SwiftTerm.Color] = [
            termColor(26, 30, 36),     // black
            termColor(198, 40, 40),    // red
            termColor(21, 128, 61),    // green
            termColor(161, 98, 7),     // yellow
            termColor(21, 101, 192),   // blue
            termColor(126, 34, 206),   // magenta
            termColor(14, 116, 144),   // cyan
            termColor(203, 213, 225),  // white
            termColor(100, 116, 139),  // bright black
            termColor(220, 38, 38),    // bright red
            termColor(22, 163, 74),    // bright green
            termColor(202, 138, 4),    // bright yellow
            termColor(37, 99, 235),    // bright blue
            termColor(147, 51, 234),   // bright magenta
            termColor(8, 145, 178),    // bright cyan
            termColor(241, 245, 249),  // bright white
        ]

        func syncLiveStateToCallbacks(terminalView: TerminalHostView) {
            onCwdChanged(currentCwd)
            onControlStateChanged(terminalView.controlModifier)
            onOptionAsMetaKeyChanged(terminalView.optionAsMetaKey)
            onTUIPassthroughChanged(isInTUIPassthrough)
            onPagerStateChanged(activePager != nil)
            onDedicatedTUIExitedChanged(dedicatedTUIExited)
        }

        func exitTUIPassthroughIfActive() {
            guard !isDedicatedTUI, isInTUIPassthrough else { return }
            tuiStartTask?.cancel()
            tuiStartTask = nil
            tuiBridge?.stop()
            if let view = terminalView {
                exitTUIPassthrough(on: view)
            } else {
                isInTUIPassthrough = false
                onTUIPassthroughChanged(false)
            }
        }

        func cancelAllTasks() {
            bannerTask?.cancel()
            bannerTask = nil
            evalTask?.cancel()
            evalTask = nil
            interruptTask?.cancel()
            interruptTask = nil
            tuiStartTask?.cancel()
            tuiStartTask = nil
            activePager = nil
            if isInTUIPassthrough || isDedicatedTUIActive {
                tuiBridge?.stop()
                isInTUIPassthrough = false
                isDedicatedTUIActive = false
            }
        }

        func updateCwdIfNeeded(_ newExternalCwd: String, on view: TerminalHostView) {
            guard newExternalCwd != lastExternalCwd else { return }
            lastExternalCwd = newExternalCwd
            guard newExternalCwd != currentCwd, !newExternalCwd.isEmpty else { return }
            currentCwd = newExternalCwd
            guard !isForwardingRawTUI, !isEvaluating, lineBuffer.isEmpty, hasSeededBanner else { return }
            view.feed(text: "\r\n")
            renderPrompt(on: view)
        }

        func attach(terminalView: TerminalHostView) {
            self.terminalView = terminalView
            if isDedicatedTUI {
                guard !hasStartedDedicatedTUI else { return }
                hasStartedDedicatedTUI = true
                let cols = lastCols > 0 ? lastCols : 80
                let rows = lastRows > 0 ? lastRows : 24
                lastCols = cols
                lastRows = rows
                startDedicatedTUI(cols: cols, rows: rows, on: terminalView)
                return
            }

            guard !hasSeededBanner else { return }
            hasSeededBanner = true

            bannerTask?.cancel()
            bannerTask = Task { @MainActor [weak self, weak terminalView] in
                guard let self, let terminalView, !Task.isCancelled else { return }
                let version = await self.shellBridge.version()
                guard !Task.isCancelled else { return }
                terminalView.feed(text: "\u{1B}[1;36mVibeArbor Terminal\u{1B}[0m · \(version)\r\n")
                terminalView.feed(text: "Type `help`, `varbor help`, or `omp` for oh-my-pi TUI. Use Ctrl+C to interrupt.\r\n")
                #if DEBUG
                terminalView.recordAccessibilityFeed("VibeArbor Terminal · \(version)\nType `help`, `varbor help`, or `omp` for oh-my-pi TUI. Use Ctrl+C to interrupt.\n")
                #endif
                self.renderPrompt(on: terminalView)
                if let initialCmd = self.initialCommand, !initialCmd.isEmpty, !self.hasExecutedInitialCommand {
                    self.hasExecutedInitialCommand = true
                    self.onInitialCommandConsumed()
                    self.lineBuffer = initialCmd
                    self.cursorIndex = initialCmd.count
                    terminalView.feed(text: initialCmd)
                    self.submitCurrentLine(on: terminalView)
                }
            }
        }

        func restartDedicatedTUI() {
            guard isDedicatedTUI, let view = terminalView else { return }
            hasStartedDedicatedTUI = true
            isDedicatedTUIActive = false
            let cols = lastCols > 0 ? lastCols : 80
            let rows = lastRows > 0 ? lastRows : 24
            startDedicatedTUI(cols: cols, rows: rows, on: view)
        }

        private func startDedicatedTUI(cols: Int, rows: Int, on view: TerminalHostView) {
            guard let tuiBridge else { return }
            let isDark = (lastAppliedColorScheme ?? .dark) == .dark
            dedicatedStartGeneration += 1
            let generation = dedicatedStartGeneration
            tuiStartTask?.cancel()
            tuiStartTask = Task { @MainActor [weak self, weak view] in
                guard let self, let view, !Task.isCancelled else { return }
                self.isDedicatedTUIActive = true
                self.dedicatedTUIExited = false
                self.onDedicatedTUIExitedChanged(false)
                let started = await tuiBridge.start(
                    cols,
                    rows,
                    isDark,
                    nil,
                    { [weak self, weak view] ansi in
                        guard let self,
                              self.dedicatedStartGeneration == generation,
                              self.isDedicatedTUIActive
                        else { return }
                        view?.feed(text: ansi)
                        #if DEBUG
                        view?.recordAccessibilityFeed(ansi)
                        #endif
                    },
                    { [weak self, weak view] in
                        guard let self, self.dedicatedStartGeneration == generation else { return }
                        self.isDedicatedTUIActive = false
                        self.dedicatedTUIExited = true
                        self.onDedicatedTUIExitedChanged(true)
                        let exitMsg = "\r\n\u{1B}[90m[oh-my-pi TUI exited — tap Restart to relaunch]\u{1B}[0m\r\n"
                        view?.feed(text: exitMsg)
                        #if DEBUG
                        view?.recordAccessibilityFeed(exitMsg)
                        #endif
                    }
                )
                guard !Task.isCancelled, self.dedicatedStartGeneration == generation else { return }
                if !started {
                    self.isDedicatedTUIActive = false
                    self.dedicatedTUIExited = true
                    self.onDedicatedTUIExitedChanged(true)
                    view.feed(text: "\r\n\u{1B}[31mUnable to start oh-my-pi TUI.\u{1B}[0m\r\n")
                    #if DEBUG
                    view.recordAccessibilityFeed("\r\nUnable to start oh-my-pi TUI.\r\n")
                    #endif
                    return
                }
                if self.lastCols > 0 && self.lastRows > 0 && (self.lastCols != cols || self.lastRows != rows) {
                    tuiBridge.resize(self.lastCols, self.lastRows)
                }
            }
        }

        func notifyControlState(_ active: Bool) {
            onControlStateChanged(active)
        }

        func notifyOptionAsMetaState(_ active: Bool) {
            onOptionAsMetaKeyChanged(active)
        }

        // MARK: - Interactive Line Editor

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            onControlStateChanged(source.controlModifier)

            if isForwardingRawTUI, let tuiBridge {
                let rawData = Data(data)
                let decoded = String(data: rawData, encoding: .utf8)
                    ?? String(data: rawData, encoding: .isoLatin1)
                    ?? String(decoding: data, as: UTF8.self)
                if !decoded.isEmpty {
                    tuiBridge.sendRawInput(decoded)
                }
                return
            }

            if let pager = activePager {
                switch pager.handleInput(Array(data)) {
                case let .render(frame):
                    source.feed(text: frame)
                    #if DEBUG
                    (source as? TerminalHostView)?.recordAccessibilityFeed(frame)
                    #endif
                case let .exit(cleanup):
                    finishPagerExit(cleanup, on: source)
                case let .printInlineAndExit(text):
                    activePager = nil
                    onPagerStateChanged(false)
                    feedInlineText(text, on: source)
                    renderPrompt(on: source)
                case .none:
                    break
                }
                return
            }

            for byte in data {
                if byte >= 0x80 {
                    escapeBuffer.removeAll()
                    handleUTF8Byte(byte, on: source)
                    continue
                }

                if !pendingUTF8Bytes.isEmpty {
                    let recovered = String(decoding: pendingUTF8Bytes, as: UTF8.self)
                    pendingUTF8Bytes.removeAll()
                    insertString(recovered, on: source)
                }

                if !escapeBuffer.isEmpty {
                    escapeBuffer.append(byte)
                    if escapeBuffer.count == 2, byte != 0x5B {
                        escapeBuffer.removeAll()
                        continue
                    }
                    if escapeBuffer.count >= 3 {
                        let sequence = escapeBuffer
                        escapeBuffer.removeAll()
                        handleEscapeSequence(sequence, on: source)
                    }
                    continue
                }

                switch byte {
                case 0x1B: // ESC
                    escapeBuffer = [0x1B]
                case 0x03: // Ctrl+C
                    handleInterrupt(on: source)
                case 0x0C: // Ctrl+L
                    clearScreen(on: source)
                case 0x01: // Ctrl+A (Home)
                    moveCursorToStart(on: source)
                case 0x05: // Ctrl+E (End / accept autosuggestion)
                    moveCursorToEnd(on: source)
                case 0x15: // Ctrl+U (Clear line)
                    resetTabCompletionState()
                    replaceLineBuffer(with: "", on: source)
                case 0x0D, 0x0A: // Enter / Return
                    submitCurrentLine(on: source)
                case 0x7F, 0x08: // Backspace / Delete
                    handleBackspace(on: source)
                case 0x09: // Tab (zsh completion)
                    handleTabCompletion(on: source)
                default:
                    if byte >= 0x20 {
                        let scalar = UnicodeScalar(byte)
                        insertString(String(scalar), on: source)
                    }
                }
            }

            if !pendingUTF8Bytes.isEmpty,
               let expected = Self.utf8SequenceLength(leadByte: pendingUTF8Bytes[0]),
               pendingUTF8Bytes.count >= expected
            {
                let decoded = String(decoding: pendingUTF8Bytes, as: UTF8.self)
                pendingUTF8Bytes.removeAll()
                insertString(decoded, on: source)
            }
        }

        private func handleUTF8Byte(_ byte: UInt8, on source: TerminalView) {
            if pendingUTF8Bytes.isEmpty {
                guard Self.utf8SequenceLength(leadByte: byte) != nil else {
                    return
                }
                pendingUTF8Bytes.append(byte)
                return
            }

            // Continuation byte must be 0x80...0xBF; otherwise flush previous and start new sequence.
            if (byte & 0b1100_0000) == 0b1000_0000 {
                pendingUTF8Bytes.append(byte)
                if let expected = Self.utf8SequenceLength(leadByte: pendingUTF8Bytes[0]),
                   pendingUTF8Bytes.count >= expected
                {
                    let decoded = String(decoding: pendingUTF8Bytes, as: UTF8.self)
                    pendingUTF8Bytes.removeAll()
                    insertString(decoded, on: source)
                }
            } else {
                let flushed = String(decoding: pendingUTF8Bytes, as: UTF8.self)
                pendingUTF8Bytes.removeAll()
                insertString(flushed, on: source)
                if Self.utf8SequenceLength(leadByte: byte) != nil {
                    pendingUTF8Bytes.append(byte)
                }
            }
        }

        private static func utf8SequenceLength(leadByte: UInt8) -> Int? {
            switch leadByte {
            case 0xC2...0xDF: return 2
            case 0xE0...0xEF: return 3
            case 0xF0...0xF4: return 4
            default: return nil
            }
        }

        private func handleEscapeSequence(_ bytes: [UInt8], on source: TerminalView) {
            guard !isEvaluating, bytes.count == 3, bytes[0] == 0x1B, bytes[1] == 0x5B else {
                return
            }
            resetTabCompletionState()
            switch bytes[2] {
            case 0x41: // Up arrow
                navigateHistory(delta: -1, on: source)
            case 0x42: // Down arrow
                navigateHistory(delta: 1, on: source)
            case 0x43: // Right arrow
                if cursorIndex == lineBuffer.count, !activeGhostSuffix.isEmpty {
                    acceptGhostSuffix(on: source)
                } else if cursorIndex < lineBuffer.count {
                    clearGhostSuffix(on: source)
                    cursorIndex += 1
                    source.feed(text: "\u{1B}[C")
                    updateGhostSuffix(on: source)
                }
            case 0x44: // Left arrow
                if cursorIndex > 0 {
                    clearGhostSuffix(on: source)
                    cursorIndex -= 1
                    source.feed(text: "\u{1B}[D")
                }
            default:
                break
            }
        }

        private func handleInterrupt(on source: TerminalView) {
            resetTabCompletionState()
            clearGhostSuffix(on: source)
            lineBuffer = ""
            cursorIndex = 0
            historyCursor = nil
            source.feed(text: "^C\r\n")
            if isEvaluating {
                interruptTask?.cancel()
                interruptTask = Task { [shellBridge] in
                    await shellBridge.interrupt()
                }
            } else {
                renderPrompt(on: source)
            }
        }

        private func clearScreen(on source: TerminalView) {
            resetTabCompletionState()
            clearGhostSuffix(on: source)
            source.feed(text: "\u{1B}[2J\u{1B}[H")
            #if DEBUG
            (source as? TerminalHostView)?.clearAccessibilityBuffer()
            #endif
            if !isEvaluating {
                renderPrompt(on: source)
                if !lineBuffer.isEmpty {
                    source.feed(text: lineBuffer)
                    moveTerminalCursorFromEnd(to: cursorIndex, on: source)
                    updateGhostSuffix(on: source)
                }
            }
        }

        private func moveCursorToStart(on source: TerminalView) {
            guard !isEvaluating else { return }
            resetTabCompletionState()
            clearGhostSuffix(on: source)
            guard cursorIndex > 0 else { return }
            source.feed(text: "\u{1B}[\(cursorIndex)D")
            cursorIndex = 0
        }

        private func moveCursorToEnd(on source: TerminalView) {
            guard !isEvaluating else { return }
            resetTabCompletionState()
            if cursorIndex == lineBuffer.count, !activeGhostSuffix.isEmpty {
                acceptGhostSuffix(on: source)
                return
            }
            clearGhostSuffix(on: source)
            guard cursorIndex < lineBuffer.count else { return }
            let delta = lineBuffer.count - cursorIndex
            source.feed(text: "\u{1B}[\(delta)C")
            cursorIndex = lineBuffer.count
            updateGhostSuffix(on: source)
        }

        private func handleBackspace(on source: TerminalView) {
            guard !isEvaluating else { return }
            resetTabCompletionState()
            clearGhostSuffix(on: source)
            guard cursorIndex > 0 else { return }
            let removeIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: cursorIndex - 1)
            lineBuffer.remove(at: removeIdx)
            cursorIndex -= 1

            let suffix = String(lineBuffer[removeIdx...])
            source.feed(text: "\u{08}\(suffix) \u{1B}[K")
            let stepsBack = suffix.count + 1
            if stepsBack > 0 {
                source.feed(text: "\u{1B}[\(stepsBack)D")
            }
            updateGhostSuffix(on: source)
        }

        private func insertString(_ text: String, on source: TerminalView) {
            guard !isEvaluating else { return }
            resetTabCompletionState()
            clearGhostSuffix(on: source)
            let insertIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: cursorIndex)
            lineBuffer.insert(contentsOf: text, at: insertIdx)
            cursorIndex += text.count

            let tailStart = lineBuffer.index(lineBuffer.startIndex, offsetBy: cursorIndex)
            let tail = String(lineBuffer[tailStart...])
            source.feed(text: "\(text)\(tail)")
            if !tail.isEmpty {
                source.feed(text: "\u{1B}[\(tail.count)D")
            }
            updateGhostSuffix(on: source)
        }

        private func navigateHistory(delta: Int, on source: TerminalView) {
            guard !history.isEmpty else { return }
            resetTabCompletionState()
            let nextIndex: Int
            if let current = historyCursor {
                nextIndex = current + delta
            } else if delta < 0 {
                nextIndex = history.count - 1
            } else {
                return
            }

            if nextIndex < 0 {
                historyCursor = 0
                replaceLineBuffer(with: history[0], on: source)
            } else if nextIndex >= history.count {
                historyCursor = nil
                replaceLineBuffer(with: "", on: source)
            } else {
                historyCursor = nextIndex
                replaceLineBuffer(with: history[nextIndex], on: source)
            }
        }

        private func replaceLineBuffer(with newText: String, on source: TerminalView) {
            clearGhostSuffix(on: source)
            if cursorIndex > 0 {
                source.feed(text: "\u{1B}[\(cursorIndex)D")
            }
            source.feed(text: "\u{1B}[K\(newText)")
            lineBuffer = newText
            cursorIndex = newText.count
            updateGhostSuffix(on: source)
        }

        private func redrawLineBuffer(with newText: String, newCursor: Int, on source: TerminalView) {
            clearGhostSuffix(on: source)
            if cursorIndex > 0 {
                source.feed(text: "\u{1B}[\(cursorIndex)D")
            }
            source.feed(text: "\u{1B}[K\(newText)")
            lineBuffer = newText
            cursorIndex = max(0, min(newText.count, newCursor))
            moveTerminalCursorFromEnd(to: cursorIndex, on: source)
        }

        private func moveTerminalCursorFromEnd(to index: Int, on source: TerminalView) {
            let delta = lineBuffer.count - index
            if delta > 0 {
                source.feed(text: "\u{1B}[\(delta)D")
            }
        }

        // MARK: - zsh Tab Completion & Autosuggestions

        private func clearGhostSuffix(on source: TerminalView) {
            guard !activeGhostSuffix.isEmpty else { return }
            activeGhostSuffix = ""
            source.feed(text: "\u{1B}[K")
        }

        private var currentPromptDisplay: String {
            let folder = URL(fileURLWithPath: currentCwd).lastPathComponent
            return folder.isEmpty ? currentCwd : folder
        }

        private var currentPromptLength: Int {
            currentPromptDisplay.count + 3 // "<display> $ "
        }

        private func updateGhostSuffix(on source: TerminalView) {
            guard !isEvaluating,
                  !isForwardingRawTUI,
                  cursorIndex == lineBuffer.count,
                  !lineBuffer.isEmpty,
                  let suffix = ShellTabCompleter.historyAutosuggestion(line: lineBuffer, history: history),
                  !suffix.isEmpty
            else {
                clearGhostSuffix(on: source)
                return
            }
            let promptAndLineCol = currentPromptLength + lineBuffer.count
            let remainingCols = max(0, lastCols - promptAndLineCol - 1)
            let visibleSuffix = String(suffix.prefix(remainingCols))
            guard !visibleSuffix.isEmpty else {
                clearGhostSuffix(on: source)
                return
            }
            activeGhostSuffix = visibleSuffix
            source.feed(text: "\u{1B}[K\u{1B}[90m\(visibleSuffix)\u{1B}[0m\u{1B}[\(visibleSuffix.count)D")
        }

        private func acceptGhostSuffix(on source: TerminalView) {
            let accepted = activeGhostSuffix
            guard !accepted.isEmpty else { return }
            clearGhostSuffix(on: source)
            lineBuffer.append(contentsOf: accepted)
            cursorIndex = lineBuffer.count
            source.feed(text: accepted)
            updateGhostSuffix(on: source)
        }

        private func resetTabCompletionState() {
            tabCompletionSeed = nil
            tabCandidates = []
            tabIndex = -1
        }

        private func handleTabCompletion(on source: TerminalView) {
            guard !isEvaluating else { return }
            clearGhostSuffix(on: source)

            if let seed = tabCompletionSeed, !tabCandidates.isEmpty {
                let nextIndex = (tabIndex + 1) % tabCandidates.count
                tabIndex = nextIndex
                let candidate = tabCandidates[nextIndex]
                let safeStart = max(0, min(lineBuffer.count, seed.tokenStart))
                let safeEnd = max(safeStart, min(lineBuffer.count, seed.tokenEnd))
                let startIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: safeStart)
                let endIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: safeEnd)
                var updated = lineBuffer
                updated.replaceSubrange(startIdx..<endIdx, with: candidate)
                let newEnd = safeStart + candidate.count
                tabCompletionSeed = (line: updated, cursor: newEnd, tokenStart: safeStart, tokenEnd: newEnd)
                redrawLineBuffer(with: updated, newCursor: newEnd, on: source)
                return
            }

            let result = ShellTabCompleter.complete(
                line: lineBuffer,
                cursorOffset: cursorIndex,
                cwd: currentCwd
            )
            guard !result.candidates.isEmpty else { return }

            let safeStart = max(0, min(lineBuffer.count, result.replacementStart))
            let safeEnd = max(safeStart, min(lineBuffer.count, result.replacementEnd))
            let startIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: safeStart)
            let endIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: safeEnd)
            let currentToken = String(lineBuffer[startIdx..<endIdx])

            if result.isUniqueMatch {
                var updated = lineBuffer
                updated.replaceSubrange(startIdx..<endIdx, with: result.insertedText)
                let newCursor = safeStart + result.insertedText.count
                redrawLineBuffer(with: updated, newCursor: newCursor, on: source)
                resetTabCompletionState()
                updateGhostSuffix(on: source)
                return
            }

            let prefixToInsert: String = {
                if !result.commonPrefix.isEmpty && result.commonPrefix.count > currentToken.count {
                    return result.commonPrefix
                }
                if !result.insertedText.isEmpty && result.insertedText.count > currentToken.count {
                    return result.insertedText
                }
                return ""
            }()

            if !prefixToInsert.isEmpty {
                var updated = lineBuffer
                updated.replaceSubrange(startIdx..<endIdx, with: prefixToInsert)
                let newCursor = safeStart + prefixToInsert.count
                redrawLineBuffer(with: updated, newCursor: newCursor, on: source)
                tabCompletionSeed = (line: updated, cursor: newCursor, tokenStart: safeStart, tokenEnd: newCursor)
            } else {
                tabCompletionSeed = (line: lineBuffer, cursor: cursorIndex, tokenStart: safeStart, tokenEnd: safeEnd)
            }

            tabCandidates = result.candidates
            tabIndex = -1
            printCompletionCandidates(result.candidates, on: source)
        }

        private func printCompletionCandidates(_ candidates: [String], on source: TerminalView) {
            guard !candidates.isEmpty else { return }
            let maxShown = 48
            let visible = Array(candidates.prefix(maxShown))
            let maxLen = visible.map(\.count).max() ?? 8
            let colWidth = min(max(maxLen + 2, 10), 40)
            let terminalWidth = max(lastCols, 40)
            let columns = max(1, terminalWidth / colWidth)

            var output = "\r\n"
            for (index, item) in visible.enumerated() {
                if columns == 1 || (index + 1) % columns == 0 || index == visible.count - 1 {
                    output += item + "\r\n"
                } else {
                    let padding = max(1, colWidth - item.count)
                    output += item + String(repeating: " ", count: padding)
                }
            }
            if candidates.count > maxShown {
                output += "\u{1B}[90m... (\(candidates.count - maxShown) more)\u{1B}[0m\r\n"
            }
            source.feed(text: output)
            renderPrompt(on: source)
            if !lineBuffer.isEmpty {
                source.feed(text: lineBuffer)
                moveTerminalCursorFromEnd(to: cursorIndex, on: source)
            }
        }

        private func submitCurrentLine(on source: TerminalView) {
            guard !isEvaluating else { return }
            resetTabCompletionState()
            clearGhostSuffix(on: source)
            let command = lineBuffer
            lineBuffer = ""
            cursorIndex = 0
            historyCursor = nil
            source.feed(text: "\r\n")

            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                renderPrompt(on: source)
                return
            }

            if history.last != command {
                history.append(command)
            }

            if trimmed == "clear" {
                clearScreen(on: source)
                return
            }

            switch OmpApprovalMode.parseTUILaunchCommand(trimmed) {
            case let .launch(approvalModeOverride):
                if let tuiBridge {
                    enterTUIPassthrough(bridge: tuiBridge, approvalModeOverride: approvalModeOverride, on: source)
                    return
                }
            case let .invalidUsage(message):
                source.feed(text: "\u{1B}[31m\(message)\u{1B}[0m\r\n")
                #if DEBUG
                (source as? TerminalHostView)?.recordAccessibilityFeed("\(message)\n")
                #endif
                renderPrompt(on: source)
                return
            case .notTUILaunch:
                break
            }

            isEvaluating = true
            evalTask?.cancel()
            evalTask = Task { @MainActor [weak self, weak source] in
                guard let self, let source, !Task.isCancelled else { return }
                let (stream, continuation) = AsyncStream<String>.makeStream()
                let streamTask = Task { @MainActor [weak source] in
                    for await chunk in stream {
                        guard !Task.isCancelled else { break }
                        let normalized = Self.normalizeLineEndings(chunk)
                        source?.feed(text: normalized)
                        #if DEBUG
                        (source as? TerminalHostView)?.recordAccessibilityFeed(normalized)
                        #endif
                    }
                }
                let ttySize = TerminalSize(
                    cols: UInt16(max(1, self.lastCols)),
                    rows: UInt16(max(1, self.lastRows))
                )
                let result = await withTaskCancellationHandler {
                    await self.shellBridge.eval(command, interactiveTTY: ttySize) { chunk in
                        continuation.yield(chunk)
                    }
                } onCancel: {
                    continuation.finish()
                    streamTask.cancel()
                }
                continuation.finish()
                await streamTask.value
                guard !Task.isCancelled else { return }
                if !result.stdout.isEmpty {
                    self.feedInlineText(result.stdout, on: source)
                }
                if !result.stderr.isEmpty {
                    let formattedErr = Self.normalizeLineEndings(result.stderr)
                    source.feed(text: "\u{1B}[31m\(formattedErr)\u{1B}[0m")
                    #if DEBUG
                    (source as? TerminalHostView)?.recordAccessibilityFeed(formattedErr)
                    #endif
                    if !result.stderr.hasSuffix("\n") {
                        source.feed(text: "\r\n")
                        #if DEBUG
                        (source as? TerminalHostView)?.recordAccessibilityFeed("\n")
                        #endif
                    }
                }
                if !result.updatedCwd.isEmpty && result.updatedCwd != self.currentCwd {
                    self.currentCwd = result.updatedCwd
                    self.lastExternalCwd = result.updatedCwd
                    self.onCwdChanged(result.updatedCwd)
                }
                if let pagerReq = result.pagerRequest {
                    let engine = TerminalPagerEngine(
                        request: pagerReq,
                        cols: max(20, self.lastCols),
                        rows: max(5, self.lastRows)
                    )
                    switch engine.start() {
                    case let .printInlineAndExit(text):
                        self.feedInlineText(text, on: source)
                        self.isEvaluating = false
                        self.renderPrompt(on: source)
                    case let .render(frame):
                        self.activePager = engine
                        self.isEvaluating = false
                        self.onPagerStateChanged(true)
                        source.feed(text: frame)
                        #if DEBUG
                        (source as? TerminalHostView)?.recordAccessibilityFeed(frame)
                        #endif
                    case let .exit(cleanup):
                        self.isEvaluating = false
                        self.finishPagerExit(cleanup, on: source)
                    case .none:
                        self.isEvaluating = false
                        self.renderPrompt(on: source)
                    }
                } else {
                    self.isEvaluating = false
                    self.renderPrompt(on: source)
                }
            }
        }

        func quitPager() {
            guard let pager = activePager, let view = terminalView else { return }
            if case let .exit(cleanup) = pager.forceQuit() {
                finishPagerExit(cleanup, on: view)
            }
        }

        private func finishPagerExit(_ cleanup: String, on source: TerminalView) {
            activePager = nil
            onPagerStateChanged(false)
            source.feed(text: cleanup)
            #if DEBUG
            (source as? TerminalHostView)?.recordAccessibilityFeed(cleanup)
            #endif
            renderPrompt(on: source)
        }

        private func feedInlineText(_ text: String, on source: TerminalView) {
            let formatted = Self.normalizeLineEndings(text)
            source.feed(text: formatted)
            #if DEBUG
            (source as? TerminalHostView)?.recordAccessibilityFeed(formatted)
            #endif
            if !text.hasSuffix("\n") {
                source.feed(text: "\r\n")
                #if DEBUG
                (source as? TerminalHostView)?.recordAccessibilityFeed("\n")
                #endif
            }
        }

        private func enterTUIPassthrough(
            bridge: TerminalTUIBridge,
            approvalModeOverride: OmpApprovalMode?,
            on source: TerminalView
        ) {
            isInTUIPassthrough = true
            onTUIPassthroughChanged(true)
            let cols = lastCols > 0 ? lastCols : 80
            let rows = lastRows > 0 ? lastRows : 24
            let isDark = (lastAppliedColorScheme ?? .dark) == .dark

            tuiStartTask?.cancel()
            tuiStartTask = Task { @MainActor [weak self, weak source] in
                guard let self, let source, !Task.isCancelled else { return }
                let started = await bridge.start(
                    cols,
                    rows,
                    isDark,
                    approvalModeOverride,
                    { [weak source] ansi in
                        source?.feed(text: ansi)
                        #if DEBUG
                        (source as? TerminalHostView)?.recordAccessibilityFeed(ansi)
                        #endif
                    },
                    { [weak self, weak source] in
                        guard let self, let source else { return }
                        self.exitTUIPassthrough(on: source)
                    }
                )
                guard !Task.isCancelled else { return }
                if !started {
                    self.exitTUIPassthrough(on: source, errorMessage: "Unable to start oh-my-pi TUI.")
                } else if self.lastCols > 0 && self.lastRows > 0 && (self.lastCols != cols || self.lastRows != rows) {
                    bridge.resize(self.lastCols, self.lastRows)
                }
            }
        }

        private func exitTUIPassthrough(on source: TerminalView, errorMessage: String? = nil) {
            guard isInTUIPassthrough else { return }
            isInTUIPassthrough = false
            onTUIPassthroughChanged(false)
            if let errorMessage, !errorMessage.isEmpty {
                source.feed(text: "\u{1B}[31m\(errorMessage)\u{1B}[0m\r\n")
            } else {
                source.feed(text: "\u{1B}[0m\r\n")
            }
            renderPrompt(on: source)
        }

        private func renderPrompt(on source: TerminalView) {
            source.feed(text: "\u{1B}[1;32m\(currentPromptDisplay)\u{1B}[0m $ ")
            #if DEBUG
            (source as? TerminalHostView)?.recordAccessibilityFeed("\(currentPromptDisplay) $ ")
            #endif
        }

        private static func normalizeLineEndings(_ text: String) -> String {
            text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
        }

        // MARK: - Required TerminalViewDelegate Methods

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard newCols > 0, newRows > 0 else { return }
            lastCols = newCols
            lastRows = newRows
            if isDedicatedTUI {
                if !hasStartedDedicatedTUI, let hostView = source as? TerminalHostView {
                    hasStartedDedicatedTUI = true
                    startDedicatedTUI(cols: newCols, rows: newRows, on: hostView)
                } else if isDedicatedTUIActive {
                    tuiBridge?.resize(newCols, newRows)
                }
            } else if isInTUIPassthrough {
                tuiBridge?.resize(newCols, newRows)
            } else if let pager = activePager {
                if case let .render(frame) = pager.resize(cols: newCols, rows: newRows) {
                    source.feed(text: frame)
                    #if DEBUG
                    (source as? TerminalHostView)?.recordAccessibilityFeed(frame)
                    #endif
                }
            }
        }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            guard let url = BrowserURLPolicy.normalizeTerminalLinkURL(request.link) else { return }
            onOpenURL(url)
        }
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                UIPasteboard.general.string = text
            }
        }
        func clipboardRead(source: TerminalView) -> Data? {
            UIPasteboard.general.string.map { Data($0.utf8) }
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

fileprivate final class TerminalHostView: TerminalView {
    var onBecomeFirstResponder: (@MainActor () -> Void)?
    var onOptionAsMetaKeyChanged: (@MainActor (Bool) -> Void)?
    var isDedicatedOmpTUI: Bool = false {
        didSet {
            updateAccessibilityIdentifier()
        }
    }

    #if DEBUG
    private var rollingAccessibilityBuffer: String = ""
    private static let maxRollingBufferChars = 16_384
    private static let isUITesting = ProcessInfo.processInfo.arguments.contains("--ui-testing")
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        optionAsMetaKey = false
        updateAccessibilityIdentifier()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        optionAsMetaKey = false
        updateAccessibilityIdentifier()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let before = optionAsMetaKey
        super.pressesBegan(presses, with: event)
        if optionAsMetaKey != before {
            onOptionAsMetaKeyChanged?(optionAsMetaKey)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        enforceSteadyCursorIfUITesting()
    }

    private func enforceSteadyCursorIfUITesting() {
        #if DEBUG
        if Self.isUITesting && window != nil {
            // DECSCUSR 2 (steady block) avoids SwiftTerm iOSCaretView infinite UIView.animate(.repeat)
            // which otherwise stalls XCTest quiescence for 60s on every tap/typeText.
            feed(text: "\u{1B}[2 q")
        }
        #endif
    }

    private func updateAccessibilityIdentifier() {
        accessibilityIdentifier = isDedicatedOmpTUI
            ? VibeArborAccessibilityID.Terminal.surfaceOmp
            : VibeArborAccessibilityID.Terminal.surfaceShell
    }

    #if DEBUG
    func clearAccessibilityBuffer() {
        rollingAccessibilityBuffer = ""
    }

    func recordAccessibilityFeed(_ raw: String) {
        guard !raw.isEmpty else { return }
        if Self.isUITesting && (
            raw.contains("\u{1B}[0 q")
                || raw.contains("\u{1B}[1 q")
                || raw.contains("\u{1B}[5 q")
                || raw.contains("\u{1B}[ q")
        ) {
            feed(text: "\u{1B}[2 q")
        }
        if raw.contains("\u{1B}[2J") || raw.contains("\u{1B}[3J") {
            rollingAccessibilityBuffer = ""
        }
        let stripped = Self.stripANSI(raw)
        guard !stripped.isEmpty else { return }
        rollingAccessibilityBuffer.append(stripped)
        if rollingAccessibilityBuffer.count > Self.maxRollingBufferChars {
            let overflow = rollingAccessibilityBuffer.count - Self.maxRollingBufferChars
            let idx = rollingAccessibilityBuffer.index(rollingAccessibilityBuffer.startIndex, offsetBy: overflow)
            rollingAccessibilityBuffer = String(rollingAccessibilityBuffer[idx...])
        }
    }

    override var accessibilityValue: String? {
        get {
            guard Self.isUITesting else {
                return super.accessibilityValue
            }
            guard window != nil, bounds.width > 0, bounds.height > 0 else {
                return nil
            }
            if contentSize.height > 2,
               contentOffset.y >= 0,
               contentOffset.y < (contentSize.height - 2),
               let page = accessibilityPageContent()
            {
                let trimmed = Self.trimTerminalPageContent(page)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
            let fallback = Self.trimTerminalPageContent(rollingAccessibilityBuffer)
            return fallback.isEmpty ? nil : fallback
        }
        set {
            _ = newValue
        }
    }

    private static func trimTerminalPageContent(_ raw: String) -> String {
        var lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                var s = String(line)
                while let last = s.last, last == " " || last == "\t" {
                    s.removeLast()
                }
                return s
            }
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func stripANSI(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            if ch == "\u{1B}" {
                let next = input.index(after: i)
                guard next < input.endIndex else { break }
                let indicator = input[next]
                if indicator == "[" {
                    // CSI sequence: ESC [ ... final byte (0x40..0x7E)
                    var j = input.index(after: next)
                    while j < input.endIndex {
                        if let ascii = input[j].asciiValue, ascii >= 0x40, ascii <= 0x7E {
                            j = input.index(after: j)
                            break
                        }
                        j = input.index(after: j)
                    }
                    i = j
                    continue
                } else if indicator == "]" {
                    // OSC sequence: ESC ] ... (BEL or ESC \)
                    var j = input.index(after: next)
                    while j < input.endIndex {
                        if input[j] == "\u{07}" {
                            j = input.index(after: j)
                            break
                        }
                        if input[j] == "\u{1B}" {
                            let afterEsc = input.index(after: j)
                            if afterEsc < input.endIndex && input[afterEsc] == "\\" {
                                j = input.index(after: afterEsc)
                                break
                            }
                        }
                        j = input.index(after: j)
                    }
                    i = j
                    continue
                } else {
                    i = input.index(after: next)
                    continue
                }
            } else if ch == "\r" {
                let next = input.index(after: i)
                if next < input.endIndex && input[next] == "\n" {
                    result.append("\n")
                    i = input.index(after: next)
                } else {
                    result.append("\n")
                    i = next
                }
                continue
            } else if ch == "\n" || ch == "\t" || !(ch.isASCII && (ch.asciiValue ?? 0) < 0x20) {
                result.append(ch)
            }
            i = input.index(after: i)
        }
        return result
    }
    #endif

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        enforceSteadyCursorIfUITesting()
        if accepted, let onBecomeFirstResponder {
            Task { @MainActor [weak self] in
                guard let self, self.isFirstResponder, self.window != nil else { return }
                onBecomeFirstResponder()
            }
        }
        return accepted
    }

    var inlinePredictionType: UITextInlinePredictionType {
        get { .no }
        set {}
    }

    var writingToolsBehavior: UIWritingToolsBehavior {
        get { .none }
        set {}
    }
}
#endif
