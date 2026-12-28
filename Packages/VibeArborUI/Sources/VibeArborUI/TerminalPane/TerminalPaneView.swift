#if os(iOS)
import Foundation
import SwiftTerm
import SwiftUI
import UIKit
import VibeArborContracts
import VibeArborCore

/// Interactive SwiftTerm terminal pane paired with a native iPadOS keyboard accessory bar.
public struct TerminalPaneView: View {
    private let title: String
    private let initialCwd: String
    private let shellBridge: ShellRuntimeBridge
    private let onCwdChanged: @MainActor (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var currentCwd: String
    @State private var controlActive: Bool = false
    @State private var controller = TerminalPaneController()

    public init(
        title: String = "Shell",
        initialCwd: String,
        shellBridge: ShellRuntimeBridge,
        onCwdChanged: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.title = title
        self.initialCwd = initialCwd
        self.shellBridge = shellBridge
        self.onCwdChanged = onCwdChanged
        self._currentCwd = State(initialValue: initialCwd)
    }

    public var body: some View {
        VStack(spacing: 0) {
            terminalHeader
            Divider()
            SwiftTermRepresentable(
                initialCwd: initialCwd,
                shellBridge: shellBridge,
                controller: controller,
                colorScheme: colorScheme,
                onCwdChanged: { updatedCwd in
                    currentCwd = updatedCwd
                    onCwdChanged(updatedCwd)
                },
                onControlStateChanged: { active in
                    if controlActive != active {
                        controlActive = active
                    }
                }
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
            Text(currentCwd)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer()
            Button {
                controller.sendBytes([0x0C]) // Ctrl+L clear
            } label: {
                Label("Clear", systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Clear Terminal (Ctrl+L)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SwiftUI.Color(.secondarySystemBackground))
    }

    private var keyboardAccessoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                AccessoryKeyButton(label: "Esc") {
                    controller.sendBytes([0x1B])
                }
                AccessoryKeyButton(label: "Tab") {
                    controller.sendBytes([0x09])
                }
                AccessoryKeyButton(label: "Ctrl", isActive: controlActive) {
                    controller.toggleControlModifier()
                }
                AccessoryKeyButton(label: "Ctrl+C", tint: .red) {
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

                AccessoryKeyButton(label: "Paste", systemImage: "doc.on.clipboard") {
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        controller.sendText(pasted)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(SwiftUI.Color(.secondarySystemBackground))
    }
}

private struct AccessoryKeyButton: View {
    let label: String?
    let systemImage: String?
    var isActive: Bool = false
    var tint: SwiftUI.Color?
    let action: () -> Void

    init(
        label: String? = nil,
        systemImage: String? = nil,
        isActive: Bool = false,
        tint: SwiftUI.Color? = nil,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.systemImage = systemImage
        self.isActive = isActive
        self.tint = tint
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
    }
}

@MainActor
private final class TerminalPaneController {
    weak var terminalView: TerminalHostView?
    weak var coordinator: SwiftTermRepresentable.Coordinator?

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
}

private struct SwiftTermRepresentable: UIViewRepresentable {
    let initialCwd: String
    let shellBridge: ShellRuntimeBridge
    let controller: TerminalPaneController
    let colorScheme: ColorScheme
    let onCwdChanged: @MainActor (String) -> Void
    let onControlStateChanged: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            initialCwd: initialCwd,
            shellBridge: shellBridge,
            onCwdChanged: onCwdChanged,
            onControlStateChanged: onControlStateChanged
        )
    }

    func makeUIView(context: Context) -> TerminalHostView {
        let view = TerminalHostView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        view.inputAccessoryView = nil
        context.coordinator.applyTheme(colorScheme: colorScheme, to: view)

        controller.terminalView = view
        controller.coordinator = context.coordinator
        context.coordinator.attach(terminalView: view)
        return view
    }

    func updateUIView(_ uiView: TerminalHostView, context: Context) {
        context.coordinator.onCwdChanged = onCwdChanged
        context.coordinator.onControlStateChanged = onControlStateChanged
        context.coordinator.applyTheme(colorScheme: colorScheme, to: uiView)
        context.coordinator.updateCwdIfNeeded(initialCwd, on: uiView)
    }

    static func dismantleUIView(_ uiView: TerminalHostView, coordinator: Coordinator) {
        coordinator.cancelAllTasks()
        uiView.terminalDelegate = nil
        closeWhenMetalIsIdle(uiView)
    }

    @MainActor
    private static func closeWhenMetalIsIdle(_ view: TerminalHostView) {
        guard !view.updateUiClosed() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { @MainActor in
            closeWhenMetalIsIdle(view)
        }
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private let shellBridge: ShellRuntimeBridge
        var onCwdChanged: @MainActor (String) -> Void
        var onControlStateChanged: @MainActor (Bool) -> Void

        private weak var terminalView: TerminalHostView?
        private var currentCwd: String
        private var lastExternalCwd: String
        private var lineBuffer: String = ""
        private var cursorIndex: Int = 0
        private var history: [String] = []
        private var historyCursor: Int?
        private var isEvaluating = false
        private var hasSeededBanner = false
        private var lastAppliedColorScheme: ColorScheme?
        private var escapeBuffer: [UInt8] = []
        private var pendingUTF8Bytes: [UInt8] = []
        private var bannerTask: Task<Void, Never>?
        private var evalTask: Task<Void, Never>?
        private var interruptTask: Task<Void, Never>?

        init(
            initialCwd: String,
            shellBridge: ShellRuntimeBridge,
            onCwdChanged: @escaping @MainActor (String) -> Void,
            onControlStateChanged: @escaping @MainActor (Bool) -> Void
        ) {
            self.currentCwd = initialCwd
            self.lastExternalCwd = initialCwd
            self.shellBridge = shellBridge
            self.onCwdChanged = onCwdChanged
            self.onControlStateChanged = onControlStateChanged
        }

        func applyTheme(colorScheme: ColorScheme, to view: TerminalHostView) {
            guard lastAppliedColorScheme != colorScheme else { return }
            lastAppliedColorScheme = colorScheme

            if colorScheme == .dark {
                let bg = UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1.0)
                let fg = UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1.0)
                view.overrideUserInterfaceStyle = .dark
                view.keyboardAppearance = .dark
                view.backgroundColor = bg
                view.nativeBackgroundColor = bg
                view.nativeForegroundColor = fg
                view.caretColor = UIColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 1.0)
                view.installColors(Self.darkANSIPalette)
            } else {
                let fg = UIColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
                view.overrideUserInterfaceStyle = .light
                view.keyboardAppearance = .light
                view.backgroundColor = UIColor.white
                view.nativeBackgroundColor = UIColor.white
                view.nativeForegroundColor = fg
                view.caretColor = UIColor.systemBlue
                view.installColors(Self.lightANSIPalette)
            }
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

        func cancelAllTasks() {
            bannerTask?.cancel()
            bannerTask = nil
            evalTask?.cancel()
            evalTask = nil
            interruptTask?.cancel()
            interruptTask = nil
        }

        func updateCwdIfNeeded(_ newExternalCwd: String, on view: TerminalHostView) {
            guard newExternalCwd != lastExternalCwd else { return }
            lastExternalCwd = newExternalCwd
            guard newExternalCwd != currentCwd, !newExternalCwd.isEmpty else { return }
            currentCwd = newExternalCwd
            guard !isEvaluating, lineBuffer.isEmpty, hasSeededBanner else { return }
            view.feed(text: "\r\n")
            renderPrompt(on: view)
        }

        func attach(terminalView: TerminalHostView) {
            self.terminalView = terminalView
            guard !hasSeededBanner else { return }
            hasSeededBanner = true

            bannerTask?.cancel()
            bannerTask = Task { @MainActor [weak self, weak terminalView] in
                guard let self, let terminalView, !Task.isCancelled else { return }
                let version = await self.shellBridge.version()
                guard !Task.isCancelled else { return }
                terminalView.feed(text: "\u{1B}[1;36mVibeArbor Terminal\u{1B}[0m · \(version)\r\n")
                terminalView.feed(text: "Type `help` or `varbor help`. Use Ctrl+C to interrupt.\r\n")
                self.renderPrompt(on: terminalView)
            }
        }

        func notifyControlState(_ active: Bool) {
            onControlStateChanged(active)
        }

        // MARK: - Interactive Line Editor

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            onControlStateChanged(source.controlModifier)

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
                case 0x05: // Ctrl+E (End)
                    moveCursorToEnd(on: source)
                case 0x15: // Ctrl+U (Clear line)
                    replaceLineBuffer(with: "", on: source)
                case 0x0D, 0x0A: // Enter / Return
                    submitCurrentLine(on: source)
                case 0x7F, 0x08: // Backspace / Delete
                    handleBackspace(on: source)
                case 0x09: // Tab
                    insertString("  ", on: source)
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
            switch bytes[2] {
            case 0x41: // Up arrow
                navigateHistory(delta: -1, on: source)
            case 0x42: // Down arrow
                navigateHistory(delta: 1, on: source)
            case 0x43: // Right arrow
                if cursorIndex < lineBuffer.count {
                    cursorIndex += 1
                    source.feed(text: "\u{1B}[C")
                }
            case 0x44: // Left arrow
                if cursorIndex > 0 {
                    cursorIndex -= 1
                    source.feed(text: "\u{1B}[D")
                }
            default:
                break
            }
        }

        private func handleInterrupt(on source: TerminalView) {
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
            source.feed(text: "\u{1B}[2J\u{1B}[H")
            if !isEvaluating {
                renderPrompt(on: source)
                if !lineBuffer.isEmpty {
                    source.feed(text: lineBuffer)
                    moveTerminalCursorFromEnd(to: cursorIndex, on: source)
                }
            }
        }

        private func moveCursorToStart(on source: TerminalView) {
            guard !isEvaluating, cursorIndex > 0 else { return }
            source.feed(text: "\u{1B}[\(cursorIndex)D")
            cursorIndex = 0
        }

        private func moveCursorToEnd(on source: TerminalView) {
            guard !isEvaluating, cursorIndex < lineBuffer.count else { return }
            let delta = lineBuffer.count - cursorIndex
            source.feed(text: "\u{1B}[\(delta)C")
            cursorIndex = lineBuffer.count
        }

        private func handleBackspace(on source: TerminalView) {
            guard !isEvaluating, cursorIndex > 0 else { return }
            let removeIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: cursorIndex - 1)
            lineBuffer.remove(at: removeIdx)
            cursorIndex -= 1

            let suffix = String(lineBuffer[removeIdx...])
            source.feed(text: "\u{08}\(suffix) ")
            let stepsBack = suffix.count + 1
            if stepsBack > 0 {
                source.feed(text: "\u{1B}[\(stepsBack)D")
            }
        }

        private func insertString(_ text: String, on source: TerminalView) {
            guard !isEvaluating else { return }
            let insertIdx = lineBuffer.index(lineBuffer.startIndex, offsetBy: cursorIndex)
            lineBuffer.insert(contentsOf: text, at: insertIdx)
            cursorIndex += text.count

            let tailStart = lineBuffer.index(lineBuffer.startIndex, offsetBy: cursorIndex)
            let tail = String(lineBuffer[tailStart...])
            source.feed(text: "\(text)\(tail)")
            if !tail.isEmpty {
                source.feed(text: "\u{1B}[\(tail.count)D")
            }
        }

        private func navigateHistory(delta: Int, on source: TerminalView) {
            guard !history.isEmpty else { return }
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
            if cursorIndex > 0 {
                source.feed(text: "\u{1B}[\(cursorIndex)D")
            }
            source.feed(text: "\u{1B}[K\(newText)")
            lineBuffer = newText
            cursorIndex = newText.count
        }

        private func moveTerminalCursorFromEnd(to index: Int, on source: TerminalView) {
            let delta = lineBuffer.count - index
            if delta > 0 {
                source.feed(text: "\u{1B}[\(delta)D")
            }
        }

        private func submitCurrentLine(on source: TerminalView) {
            guard !isEvaluating else { return }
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

            isEvaluating = true
            evalTask?.cancel()
            evalTask = Task { @MainActor [weak self, weak source] in
                guard let self, let source, !Task.isCancelled else { return }
                let result = await self.shellBridge.eval(command)
                guard !Task.isCancelled else { return }
                if !result.stdout.isEmpty {
                    source.feed(text: Self.normalizeLineEndings(result.stdout))
                    if !result.stdout.hasSuffix("\n") {
                        source.feed(text: "\r\n")
                    }
                }
                if !result.stderr.isEmpty {
                    let formattedErr = Self.normalizeLineEndings(result.stderr)
                    source.feed(text: "\u{1B}[31m\(formattedErr)\u{1B}[0m")
                    if !result.stderr.hasSuffix("\n") {
                        source.feed(text: "\r\n")
                    }
                }
                if !result.updatedCwd.isEmpty && result.updatedCwd != self.currentCwd {
                    self.currentCwd = result.updatedCwd
                    self.lastExternalCwd = result.updatedCwd
                    self.onCwdChanged(result.updatedCwd)
                }
                self.isEvaluating = false
                self.renderPrompt(on: source)
            }
        }

        private func renderPrompt(on source: TerminalView) {
            let folder = URL(fileURLWithPath: currentCwd).lastPathComponent
            let display = folder.isEmpty ? currentCwd : folder
            source.feed(text: "\u{1B}[1;32m\(display)\u{1B}[0m $ ")
        }

        private static func normalizeLineEndings(_ text: String) -> String {
            text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
        }

        // MARK: - Required TerminalViewDelegate Methods

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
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

private final class TerminalHostView: TerminalView {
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
