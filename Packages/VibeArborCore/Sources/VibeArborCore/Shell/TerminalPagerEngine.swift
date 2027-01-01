import Foundation
import VibeArborContracts

/// Action emitted by `TerminalPagerEngine` for the host terminal view to render or exit.
public enum TerminalPagerAction: Sendable, Equatable {
    case render(String)
    case exit(String)
    case printInlineAndExit(String)
    case none
}

/// Pure-Swift VT100/ANSI state machine implementing interactive `less`/`more` paging.
public final class TerminalPagerEngine {
    private struct StyledCell {
        let character: Character
        let width: Int
        let sgrState: String
    }

    private struct LogicalLine {
        let lineNumber: Int
        let cells: [StyledCell]
        let plainText: String
    }

    private struct VisualLine {
        let logicalLine: Int
        let isFirstSlice: Bool
        let cells: [StyledCell]
        let plainText: String
    }

    public let request: ShellPagerRequest

    private let sanitizedTitle: String
    private var cols: Int
    private var rows: Int
    private var logicalLines: [LogicalLine] = []
    private var docVisualLines: [VisualLine] = []
    private var helpVisualLines: [VisualLine] = []

    private var topOffset: Int = 0
    private var helpTopOffset: Int = 0
    private var horizontalOffset: Int = 0
    private var showingHelp: Bool = false

    private var numericPrefix: Int?
    private var transientMessage: String?

    private var activeSearch: String?
    private var searchDirectionForward: Bool = true
    private var isEnteringSearch: Bool = false
    private var searchDraft: String = ""
    private var searchDraftForward: Bool = true

    private var pendingUTF8Bytes: [UInt8] = []

    public init(request: ShellPagerRequest, cols: Int, rows: Int) {
        self.request = request
        self.sanitizedTitle = Self.sanitizeStatusText(request.title)
        self.cols = max(20, cols)
        self.rows = max(5, rows)
        self.logicalLines = Self.parseLogicalLines(
            request.content,
            rawControlChars: request.rawControlChars
        )
        rebuildLayout(preservingLogicalLine: nil)
    }

    // MARK: - Read-only Inspection State

    public var currentTopVisualLine: Int {
        showingHelp ? helpTopOffset : topOffset
    }

    public var currentLogicalTopLine: Int {
        let lines = activeVisualLines
        guard !lines.isEmpty else { return 1 }
        let idx = min(currentTopVisualLine, lines.count - 1)
        return lines[idx].logicalLine
    }

    public var currentHorizontalOffset: Int {
        horizontalOffset
    }

    public var visualLineCount: Int {
        activeVisualLines.count
    }

    public var isShowingHelp: Bool {
        showingHelp
    }

    public var currentActiveSearch: String? {
        activeSearch
    }

    public var currentTransientMessage: String? {
        transientMessage
    }

    // MARK: - Lifecycle & Sizing

    public func start() -> TerminalPagerAction {
        if request.quitIfOneScreen,
           docVisualLines.count <= bodyRows,
           request.initialSearch == nil
        {
            return .printInlineAndExit(request.content)
        }

        if request.startAtEnd {
            topOffset = maxDocTopOffset
        } else if let initialLine = request.initialLine {
            jumpToLogicalLine(initialLine)
        } else if let initialSearch = request.initialSearch, !initialSearch.isEmpty {
            activeSearch = initialSearch
            searchDirectionForward = true
            if !jumpToNextMatch(forward: true, fromTop: true) {
                transientMessage = "Pattern not found"
            }
        } else {
            topOffset = 0
        }

        let enterSeq = request.noInit ? "\u{1B}[?25l" : "\u{1B}[?1049h\u{1B}[?25l"
        return .render(enterSeq + renderFrame())
    }

    public func resize(cols: Int, rows: Int) -> TerminalPagerAction {
        let newCols = max(20, cols)
        let newRows = max(5, rows)
        if newCols == self.cols && newRows == self.rows {
            return .none
        }
        let savedLogical = currentLogicalTopLine
        self.cols = newCols
        self.rows = newRows
        rebuildLayout(preservingLogicalLine: showingHelp ? nil : savedLogical)
        return .render(renderFrame())
    }

    public func forceQuit() -> TerminalPagerAction {
        isEnteringSearch = false
        searchDraft = ""
        showingHelp = false
        numericPrefix = nil
        transientMessage = nil
        return exitAction()
    }

    // MARK: - Input Handling

    public func handleInput(_ bytes: [UInt8]) -> TerminalPagerAction {
        guard !bytes.isEmpty else { return .none }

        var idx = 0
        var lastAction: TerminalPagerAction = .none

        func acceptAction(_ action: TerminalPagerAction) -> Bool {
            switch action {
            case .exit, .printInlineAndExit:
                lastAction = action
                return true
            case .render:
                lastAction = action
                return false
            case .none:
                return false
            }
        }

        while idx < bytes.count {
            let b = bytes[idx]

            if b >= 0x80 {
                if let ch = consumeUTF8Byte(b) {
                    if acceptAction(handleCharacter(ch)) {
                        return lastAction
                    }
                }
                idx += 1
                continue
            }

            if !pendingUTF8Bytes.isEmpty {
                let flushed = String(decoding: pendingUTF8Bytes, as: UTF8.self)
                pendingUTF8Bytes.removeAll()
                for ch in flushed {
                    if acceptAction(handleCharacter(ch)) {
                        return lastAction
                    }
                }
            }

            if b == 0x1B {
                let remaining = Array(bytes[idx...])
                if let consumed = parseEscapeSequence(remaining) {
                    idx += consumed.count
                    if acceptAction(handleEscapeAction(consumed.action)) {
                        return lastAction
                    }
                    continue
                }
                if acceptAction(handleStandaloneEscape()) {
                    return lastAction
                }
                idx += 1
                continue
            }

            if acceptAction(handleControlOrASCIIByte(b)) {
                return lastAction
            }
            idx += 1
        }

        return lastAction
    }

    private enum EscapeSequenceAction {
        case up
        case down
        case right
        case left
        case home
        case end
        case pageUp
        case pageDown
        case ignored
    }

    private func parseEscapeSequence(_ slice: [UInt8]) -> (action: EscapeSequenceAction, count: Int)? {
        guard slice.count >= 2, slice[0] == 0x1B else { return nil }

        // Alt+v (Meta-v) -> PageUp
        if slice[1] == UInt8(ascii: "v") || slice[1] == UInt8(ascii: "V") {
            return (.pageUp, 2)
        }

        // SS3: ESC O <final>
        if slice[1] == 0x4F, slice.count >= 3 {
            switch slice[2] {
            case 0x41: return (.up, 3)
            case 0x42: return (.down, 3)
            case 0x43: return (.right, 3)
            case 0x44: return (.left, 3)
            case 0x48: return (.home, 3)
            case 0x46: return (.end, 3)
            default: return (.ignored, 3)
            }
        }

        // CSI: ESC [ ... <final>
        if slice[1] == 0x5B {
            var end = 2
            while end < slice.count {
                let byte = slice[end]
                if byte >= 0x40 && byte <= 0x7E {
                    let count = end + 1
                    let params = String(bytes: slice[2..<end], encoding: .ascii) ?? ""
                    switch byte {
                    case 0x41: return (.up, count)
                    case 0x42: return (.down, count)
                    case 0x43: return (.right, count)
                    case 0x44: return (.left, count)
                    case 0x48: return (.home, count)
                    case 0x46: return (.end, count)
                    case 0x7E: // '~'
                        let primary = params.split(separator: ";").first.map(String.init) ?? params
                        switch primary {
                        case "5": return (.pageUp, count)
                        case "6": return (.pageDown, count)
                        case "1", "7": return (.home, count)
                        case "4", "8": return (.end, count)
                        default: return (.ignored, count)
                        }
                    default:
                        return (.ignored, count)
                    }
                }
                end += 1
            }
        }

        return nil
    }

    private func handleEscapeAction(_ seq: EscapeSequenceAction) -> TerminalPagerAction {
        if seq == .ignored || isEnteringSearch {
            return .none
        }
        transientMessage = nil
        switch seq {
        case .up:
            let step = takeCountOrOne()
            return scrollLines(-step)
        case .down:
            let step = takeCountOrOne()
            return scrollLines(step)
        case .left:
            numericPrefix = nil
            return scrollHorizontal(-horizontalStepWidth)
        case .right:
            numericPrefix = nil
            return scrollHorizontal(horizontalStepWidth)
        case .home:
            return handleGoTop()
        case .end:
            return handleGoBottom()
        case .pageUp:
            let pages = takeCountOrOne()
            return scrollLines(-(pages * pageStepRows))
        case .pageDown:
            let pages = takeCountOrOne()
            return pageForward(pages: pages)
        case .ignored:
            return .none
        }
    }

    private func handleStandaloneEscape() -> TerminalPagerAction {
        if isEnteringSearch {
            isEnteringSearch = false
            searchDraft = ""
            return .render(renderFrame())
        }
        if numericPrefix != nil || transientMessage != nil {
            numericPrefix = nil
            transientMessage = nil
            return .render(renderFrame())
        }
        return .none
    }

    private func handleControlOrASCIIByte(_ byte: UInt8) -> TerminalPagerAction {
        if isEnteringSearch {
            switch byte {
            case 0x03: // Ctrl+C
                isEnteringSearch = false
                searchDraft = ""
                return .render(renderFrame())
            case 0x0D, 0x0A: // Enter
                return commitSearchDraft()
            case 0x7F, 0x08: // Backspace
                if searchDraft.isEmpty {
                    isEnteringSearch = false
                } else {
                    searchDraft.removeLast()
                }
                return .render(renderFrame())
            default:
                if byte >= 0x20 {
                    searchDraft.append(Character(UnicodeScalar(byte)))
                    return .render(renderFrame())
                }
                return .none
            }
        }

        switch byte {
        case 0x03: // Ctrl+C
            if showingHelp {
                showingHelp = false
                numericPrefix = nil
                transientMessage = nil
                return .render(renderFrame())
            }
            return exitAction()
        case 0x0C: // Ctrl+L
            numericPrefix = nil
            return .render("\u{1B}[2J" + renderFrame())
        case 0x07: // Ctrl+G
            numericPrefix = nil
            transientMessage = detailedStatusString()
            return .render(renderFrame())
        case 0x0E, 0x05, 0x0D, 0x0A: // Ctrl+N, Ctrl+E, Enter, LF
            let step = takeCountOrOne()
            return scrollLines(step)
        case 0x10, 0x19: // Ctrl+P, Ctrl+Y
            let step = takeCountOrOne()
            return scrollLines(-step)
        case 0x06, 0x16: // Ctrl+F, Ctrl+V
            let pages = takeCountOrOne()
            return pageForward(pages: pages)
        case 0x02: // Ctrl+B
            let pages = takeCountOrOne()
            return scrollLines(-(pages * pageStepRows))
        case 0x04: // Ctrl+D
            let halves = takeCountOrOne()
            return scrollLines(halves * halfPageRows)
        case 0x15: // Ctrl+U
            let halves = takeCountOrOne()
            return scrollLines(-(halves * halfPageRows))
        default:
            if byte >= 0x20 {
                return handleCharacter(Character(UnicodeScalar(byte)))
            }
            return .none
        }
    }

    private func handleCharacter(_ ch: Character) -> TerminalPagerAction {
        if isEnteringSearch {
            searchDraft.append(ch)
            return .render(renderFrame())
        }

        transientMessage = nil

        if let ascii = ch.asciiValue, ascii >= UInt8(ascii: "0"), ascii <= UInt8(ascii: "9") {
            let digit = Int(ascii - UInt8(ascii: "0"))
            let current = numericPrefix ?? 0
            numericPrefix = min(1_000_000, current * 10 + digit)
            return .none
        }

        switch ch {
        case "q", "Q":
            numericPrefix = nil
            if showingHelp {
                showingHelp = false
                return .render(renderFrame())
            }
            return exitAction()
        case "j", "e":
            return scrollLines(takeCountOrOne())
        case "k", "y":
            return scrollLines(-takeCountOrOne())
        case " ", "f":
            return pageForward(pages: takeCountOrOne())
        case "b":
            return scrollLines(-(takeCountOrOne() * pageStepRows))
        case "d":
            return scrollLines(takeCountOrOne() * halfPageRows)
        case "u":
            return scrollLines(-(takeCountOrOne() * halfPageRows))
        case "g", "<":
            return handleGoTop()
        case "G", ">":
            return handleGoBottom()
        case "p", "%":
            let pct = min(100, max(0, numericPrefix ?? 0))
            numericPrefix = nil
            let target = (activeMaxTopOffset * pct) / 100
            setCurrentTopOffset(target)
            return .render(renderFrame())
        case "/":
            numericPrefix = nil
            isEnteringSearch = true
            searchDraft = ""
            searchDraftForward = true
            return .render(renderFrame())
        case "?":
            numericPrefix = nil
            isEnteringSearch = true
            searchDraft = ""
            searchDraftForward = false
            return .render(renderFrame())
        case "n":
            numericPrefix = nil
            return repeatSearch(reverseDirection: false)
        case "N":
            numericPrefix = nil
            return repeatSearch(reverseDirection: true)
        case "h", "H":
            numericPrefix = nil
            showingHelp.toggle()
            return .render(renderFrame())
        case "=":
            numericPrefix = nil
            transientMessage = detailedStatusString()
            return .render(renderFrame())
        case "r":
            numericPrefix = nil
            return .render("\u{1B}[2J" + renderFrame())
        default:
            numericPrefix = nil
            return .none
        }
    }

    // MARK: - Navigation Helpers

    private var bodyRows: Int {
        max(1, rows - 1)
    }

    private var pageStepRows: Int {
        max(1, bodyRows - 1)
    }

    private var halfPageRows: Int {
        max(1, bodyRows / 2)
    }

    private var gutterWidth: Int {
        guard request.showLineNumbers, !showingHelp else { return 0 }
        let digits = max(3, String(max(1, logicalLines.count)).count)
        return digits + 1
    }

    private var contentWidth: Int {
        max(1, cols - gutterWidth)
    }

    private var horizontalStepWidth: Int {
        max(1, min(8, contentWidth / 2))
    }

    private var activeVisualLines: [VisualLine] {
        showingHelp ? helpVisualLines : docVisualLines
    }

    private var maxDocTopOffset: Int {
        max(0, docVisualLines.count - bodyRows)
    }

    private var activeMaxTopOffset: Int {
        max(0, activeVisualLines.count - bodyRows)
    }

    private func setCurrentTopOffset(_ value: Int) {
        let clamped = max(0, min(activeMaxTopOffset, value))
        if showingHelp {
            helpTopOffset = clamped
        } else {
            topOffset = clamped
        }
    }

    private func takeCountOrOne() -> Int {
        let val = max(1, numericPrefix ?? 1)
        numericPrefix = nil
        return val
    }

    private func exitAction() -> TerminalPagerAction {
        let seq = request.noInit ? "\u{1B}[?25h\r\n" : "\u{1B}[?25h\u{1B}[?1049l"
        return .exit(seq)
    }

    private func scrollLines(_ delta: Int) -> TerminalPagerAction {
        setCurrentTopOffset(currentTopVisualLine + delta)
        return .render(renderFrame())
    }

    private func pageForward(pages: Int) -> TerminalPagerAction {
        if request.quitAtEOF, !showingHelp, topOffset >= maxDocTopOffset {
            return exitAction()
        }
        return scrollLines(pages * pageStepRows)
    }

    private func handleGoTop() -> TerminalPagerAction {
        if let n = numericPrefix {
            numericPrefix = nil
            jumpToLogicalLine(n)
        } else {
            setCurrentTopOffset(0)
        }
        return .render(renderFrame())
    }

    private func handleGoBottom() -> TerminalPagerAction {
        if let n = numericPrefix {
            numericPrefix = nil
            jumpToLogicalLine(n)
        } else {
            setCurrentTopOffset(activeMaxTopOffset)
        }
        return .render(renderFrame())
    }

    private func scrollHorizontal(_ delta: Int) -> TerminalPagerAction {
        guard request.chopLongLines, !showingHelp else { return .none }
        let maxLineWidth = docVisualLines
            .map { $0.cells.reduce(0) { $0 + $1.width } }
            .max() ?? 0
        let maxHoriz = max(0, maxLineWidth - contentWidth)
        let updated = max(0, min(maxHoriz, horizontalOffset + delta))
        if updated == horizontalOffset {
            return .none
        }
        horizontalOffset = updated
        return .render(renderFrame())
    }

    private func jumpToLogicalLine(_ targetLine: Int) {
        let clamped = max(1, targetLine)
        let lines = activeVisualLines
        guard !lines.isEmpty else {
            setCurrentTopOffset(0)
            return
        }
        if let idx = lines.firstIndex(where: { $0.logicalLine >= clamped }) {
            setCurrentTopOffset(idx)
        } else {
            setCurrentTopOffset(activeMaxTopOffset)
        }
    }

    // MARK: - Search

    private func commitSearchDraft() -> TerminalPagerAction {
        isEnteringSearch = false
        let draft = searchDraft
        searchDraft = ""
        if !draft.isEmpty {
            activeSearch = draft
            searchDirectionForward = searchDraftForward
            if !jumpToNextMatch(forward: searchDraftForward, fromTop: false) {
                transientMessage = "Pattern not found"
            }
        } else if activeSearch != nil {
            searchDirectionForward = searchDraftForward
            if !jumpToNextMatch(forward: searchDraftForward, fromTop: false) {
                transientMessage = "Pattern not found"
            }
        }
        return .render(renderFrame())
    }

    private func repeatSearch(reverseDirection: Bool) -> TerminalPagerAction {
        guard activeSearch != nil else {
            transientMessage = "No previous pattern"
            return .render(renderFrame())
        }
        let forward = reverseDirection ? !searchDirectionForward : searchDirectionForward
        if !jumpToNextMatch(forward: forward, fromTop: false) {
            transientMessage = "Pattern not found"
        }
        return .render(renderFrame())
    }

    private func isSearchCaseInsensitive(for pattern: String) -> Bool {
        if request.ignoreCase {
            return true
        }
        if request.smartCase {
            return !pattern.contains(where: { $0.isUppercase })
        }
        return false
    }

    private func jumpToNextMatch(forward: Bool, fromTop: Bool) -> Bool {
        guard let pattern = activeSearch, !pattern.isEmpty else { return false }
        let lines = activeVisualLines
        guard !lines.isEmpty else { return false }
        let caseInsensitive = isSearchCaseInsensitive(for: pattern)

        if forward {
            let startIdx = fromTop ? 0 : min(lines.count - 1, currentTopVisualLine + 1)
            for idx in startIdx..<lines.count where lineMatches(lines[idx].plainText, pattern: pattern, caseInsensitive: caseInsensitive) {
                setCurrentTopOffset(idx)
                return true
            }
            // Wrap around from top if not starting from top
            if !fromTop {
                for idx in 0..<startIdx where lineMatches(lines[idx].plainText, pattern: pattern, caseInsensitive: caseInsensitive) {
                    setCurrentTopOffset(idx)
                    return true
                }
            }
        } else {
            let startIdx = max(0, currentTopVisualLine - 1)
            if currentTopVisualLine > 0 {
                for idx in stride(from: startIdx, through: 0, by: -1)
                    where lineMatches(lines[idx].plainText, pattern: pattern, caseInsensitive: caseInsensitive)
                {
                    setCurrentTopOffset(idx)
                    return true
                }
            }
            for idx in stride(from: lines.count - 1, through: currentTopVisualLine, by: -1)
                where lineMatches(lines[idx].plainText, pattern: pattern, caseInsensitive: caseInsensitive)
            {
                setCurrentTopOffset(idx)
                return true
            }
        }
        return false
    }

    private func lineMatches(_ haystack: String, pattern: String, caseInsensitive: Bool) -> Bool {
        let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        return haystack.range(of: pattern, options: options) != nil
    }

    private func matchCharacterFlags(in plainText: String, pattern: String?) -> [Bool] {
        let chars = Array(plainText)
        var flags = Array(repeating: false, count: chars.count)
        guard let pattern, !pattern.isEmpty else { return flags }

        let caseInsensitive = isSearchCaseInsensitive(for: pattern)
        let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        var searchStart = plainText.startIndex
        while searchStart < plainText.endIndex,
              let range = plainText.range(of: pattern, options: options, range: searchStart..<plainText.endIndex)
        {
            if range.isEmpty { break }
            let startOffset = plainText.distance(from: plainText.startIndex, to: range.lowerBound)
            let endOffset = plainText.distance(from: plainText.startIndex, to: range.upperBound)
            for idx in max(0, startOffset)..<min(chars.count, endOffset) {
                flags[idx] = true
            }
            searchStart = range.upperBound
        }
        return flags
    }

    // MARK: - Layout & Rendering

    private func rebuildLayout(preservingLogicalLine: Int?) {
        let width = contentWidth
        docVisualLines = Self.buildVisualLines(
            from: logicalLines,
            contentWidth: width,
            chopLongLines: request.chopLongLines
        )
        let helpLogical = Self.parseLogicalLines(Self.helpText, rawControlChars: false)
        helpVisualLines = Self.buildVisualLines(
            from: helpLogical,
            contentWidth: max(1, cols),
            chopLongLines: false
        )

        if let logical = preservingLogicalLine {
            jumpToLogicalLine(logical)
        } else {
            topOffset = max(0, min(maxDocTopOffset, topOffset))
        }
        if request.chopLongLines {
            let maxLineWidth = docVisualLines
                .map { $0.cells.reduce(0) { $0 + $1.width } }
                .max() ?? 0
            horizontalOffset = max(0, min(max(0, maxLineWidth - width), horizontalOffset))
        } else {
            horizontalOffset = 0
        }
        helpTopOffset = max(0, min(max(0, helpVisualLines.count - bodyRows), helpTopOffset))
    }

    private func renderFrame() -> String {
        var out = ""
        out.reserveCapacity(cols * rows * 2)

        let lines = activeVisualLines
        let top = currentTopVisualLine
        let digits = max(3, String(max(1, logicalLines.count)).count)
        let gutterW = gutterWidth
        let availContentWidth = contentWidth

        for screenRow in 1...bodyRows {
            out.append("\u{1B}[\(screenRow);1H")
            let lineIdx = top + (screenRow - 1)
            if lineIdx < lines.count {
                let vline = lines[lineIdx]
                if gutterW > 0 {
                    if vline.isFirstSlice {
                        let numStr = String(vline.logicalLine)
                        let pad = String(repeating: " ", count: max(0, digits - numStr.count))
                        out.append("\u{1B}[90m\(pad)\(numStr) \u{1B}[0m")
                    } else {
                        out.append(String(repeating: " ", count: gutterW))
                    }
                }
                out.append(renderVisualLine(vline, maxWidth: availContentWidth))
                out.append("\u{1B}[0m\u{1B}[K")
            } else {
                out.append("\u{1B}[90m~\u{1B}[0m\u{1B}[K")
            }
        }

        // Bottom row: truncate to at most `max(1, cols - 1)` visual columns and emit NO trailing `\r\n`.
        out.append("\u{1B}[\(rows);1H")
        let maxStatusCols = max(1, cols - 1)

        if isEnteringSearch {
            let prefix = searchDraftForward ? "/" : "?"
            let cleanDraft = Self.sanitizeStatusText(searchDraft)
            let prompt = Self.truncateDisplayWidth(prefix + cleanDraft, maxWidth: maxStatusCols)
            out.append("\u{1B}[K\(prompt)\u{1B}[?25h")
        } else {
            let rawStatus = Self.sanitizeStatusText(transientMessage ?? statusLineString())
            let status = Self.truncateDisplayWidth(rawStatus, maxWidth: maxStatusCols)
            out.append("\u{1B}[7m\(status)\u{1B}[0m\u{1B}[K\u{1B}[?25l")
        }

        return out
    }

    private func renderVisualLine(_ line: VisualLine, maxWidth: Int) -> String {
        let matchFlags = matchCharacterFlags(in: line.plainText, pattern: activeSearch)
        let cells = line.cells
        if cells.isEmpty {
            return ""
        }

        var startIdx = 0
        var leadingSpace = false
        if request.chopLongLines, !showingHelp, horizontalOffset > 0 {
            var skippedCols = 0
            while startIdx < cells.count && skippedCols < horizontalOffset {
                let w = cells[startIdx].width
                if skippedCols + w > horizontalOffset {
                    leadingSpace = true
                    startIdx += 1
                    break
                }
                skippedCols += w
                startIdx += 1
            }
        }

        var out = ""
        var usedCols = 0
        if leadingSpace && usedCols < maxWidth {
            out.append(" ")
            usedCols += 1
        }

        var currentSGR = ""
        var currentHighlighted = false
        var idx = startIdx
        while idx < cells.count {
            let cell = cells[idx]
            if request.chopLongLines && !showingHelp && (usedCols + cell.width > maxWidth) {
                break
            }

            let wantHighlight = idx < matchFlags.count && matchFlags[idx]
            if cell.sgrState != currentSGR {
                if !currentSGR.isEmpty {
                    out.append("\u{1B}[0m")
                    currentHighlighted = false
                }
                if !cell.sgrState.isEmpty {
                    out.append(cell.sgrState)
                }
                currentSGR = cell.sgrState
            }
            if wantHighlight != currentHighlighted {
                out.append(wantHighlight ? "\u{1B}[7m" : "\u{1B}[27m")
                currentHighlighted = wantHighlight
            }
            out.append(cell.character)
            usedCols += cell.width
            idx += 1
        }

        if currentHighlighted || !currentSGR.isEmpty {
            out.append("\u{1B}[0m")
        }
        return out
    }

    private func statusLineString() -> String {
        let lines = activeVisualLines
        let total = lines.count
        if showingHelp {
            if total == 0 {
                return "HELP -- Press q to return"
            }
            let first = helpTopOffset + 1
            let last = min(total, helpTopOffset + bodyRows)
            return "HELP -- Press q to return (lines \(first)-\(last)/\(total))"
        }
        let prefix = sanitizedTitle.isEmpty ? "" : "\(sanitizedTitle) "
        if total == 0 {
            return "\(prefix)(END)"
        }
        let first = topOffset + 1
        let last = min(total, topOffset + bodyRows)
        if last >= total {
            return "\(prefix)lines \(first)-\(last)/\(total) (END)"
        }
        let pct = min(100, (last * 100) / max(1, total))
        return "\(prefix)lines \(first)-\(last)/\(total) \(pct)%"
    }

    private func detailedStatusString() -> String {
        let lines = activeVisualLines
        let total = lines.count
        if total == 0 {
            return sanitizedTitle.isEmpty ? "(empty)" : "\(sanitizedTitle) (empty)"
        }
        let first = currentTopVisualLine + 1
        let last = min(total, currentTopVisualLine + bodyRows)
        let pct = min(100, (last * 100) / max(1, total))
        let logicalTop = currentLogicalTopLine
        let logicalTotal = max(1, logicalLines.count)
        let prefix = sanitizedTitle.isEmpty ? "" : "\(sanitizedTitle) "
        return "\(prefix)line \(logicalTop)/\(logicalTotal) (visual \(first)-\(last)/\(total) \(pct)%)"
    }

    // MARK: - UTF-8 & ANSI Parsing

    private func consumeUTF8Byte(_ byte: UInt8) -> Character? {
        if pendingUTF8Bytes.isEmpty {
            guard Self.utf8Length(leadByte: byte) != nil else { return nil }
            pendingUTF8Bytes.append(byte)
            return nil
        }
        if (byte & 0b1100_0000) == 0b1000_0000 {
            pendingUTF8Bytes.append(byte)
            if let expected = Self.utf8Length(leadByte: pendingUTF8Bytes[0]),
               pendingUTF8Bytes.count >= expected
            {
                let decoded = String(decoding: pendingUTF8Bytes, as: UTF8.self)
                pendingUTF8Bytes.removeAll()
                return decoded.first
            }
            return nil
        } else {
            pendingUTF8Bytes.removeAll()
            if Self.utf8Length(leadByte: byte) != nil {
                pendingUTF8Bytes.append(byte)
            }
            return nil
        }
    }

    private static func utf8Length(leadByte: UInt8) -> Int? {
        switch leadByte {
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return nil
        }
    }

    private static func parseLogicalLines(_ content: String, rawControlChars: Bool) -> [LogicalLine] {
        var normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.hasSuffix("\n") {
            normalized.removeLast()
        }
        if normalized.isEmpty && content.isEmpty {
            return []
        }

        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [LogicalLine] = []
        result.reserveCapacity(rawLines.count)

        for (index, rawLine) in rawLines.enumerated() {
            let parsed = parseSingleLogicalLine(
                String(rawLine),
                lineNumber: index + 1,
                rawControlChars: rawControlChars
            )
            result.append(parsed)
        }
        return result
    }

    private static func parseSingleLogicalLine(
        _ line: String,
        lineNumber: Int,
        rawControlChars: Bool
    ) -> LogicalLine {
        var cells: [StyledCell] = []
        var plain = ""
        var activeSGR = ""
        var visualCol = 0

        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\u{1B}" {
                let next = line.index(after: idx)
                if next >= line.endIndex {
                    break
                }
                let indicator = line[next]
                if indicator == "[" {
                    var j = line.index(after: next)
                    var finalByte: Character?
                    while j < line.endIndex {
                        let c = line[j]
                        if let ascii = c.asciiValue, ascii >= 0x40, ascii <= 0x7E {
                            finalByte = c
                            j = line.index(after: j)
                            break
                        }
                        j = line.index(after: j)
                    }
                    if rawControlChars, finalByte == "m" {
                        let seq = String(line[idx..<j])
                        activeSGR = applySGR(seq, current: activeSGR)
                    }
                    idx = j
                    continue
                } else if indicator == "]" {
                    var j = line.index(after: next)
                    while j < line.endIndex {
                        if line[j] == "\u{07}" {
                            j = line.index(after: j)
                            break
                        }
                        if line[j] == "\u{1B}" {
                            let afterEsc = line.index(after: j)
                            if afterEsc < line.endIndex && line[afterEsc] == "\\" {
                                j = line.index(after: afterEsc)
                                break
                            }
                        }
                        j = line.index(after: j)
                    }
                    idx = j
                    continue
                } else {
                    idx = line.index(after: next)
                    continue
                }
            }

            if ch == "\t" {
                let spaces = 8 - (visualCol % 8)
                for _ in 0..<spaces {
                    cells.append(StyledCell(character: " ", width: 1, sgrState: activeSGR))
                    plain.append(" ")
                }
                visualCol += spaces
                idx = line.index(after: idx)
                continue
            }

            if let ascii = ch.asciiValue, ascii < 0x20 {
                idx = line.index(after: idx)
                continue
            }

            let w = displayWidth(of: ch)
            cells.append(StyledCell(character: ch, width: w, sgrState: activeSGR))
            plain.append(ch)
            visualCol += w
            idx = line.index(after: idx)
        }

        return LogicalLine(lineNumber: lineNumber, cells: cells, plainText: plain)
    }

    private static func applySGR(_ seq: String, current: String) -> String {
        guard seq.hasPrefix("\u{1B}["), seq.hasSuffix("m") else { return current }
        let inner = String(seq.dropFirst(2).dropLast(1))
        if inner.isEmpty || inner == "0" || inner == "00" {
            return ""
        }
        let parts = inner.split(separator: ";", omittingEmptySubsequences: false)
        if parts.first == "0" {
            if parts.count == 1 {
                return ""
            }
            return seq
        }
        if current.isEmpty {
            return seq
        }
        return current + seq
    }

    private static func buildVisualLines(
        from logicalLines: [LogicalLine],
        contentWidth: Int,
        chopLongLines: Bool
    ) -> [VisualLine] {
        let width = max(1, contentWidth)
        var result: [VisualLine] = []
        result.reserveCapacity(logicalLines.count)

        for logical in logicalLines {
            if logical.cells.isEmpty || chopLongLines {
                result.append(
                    VisualLine(
                        logicalLine: logical.lineNumber,
                        isFirstSlice: true,
                        cells: logical.cells,
                        plainText: logical.plainText
                    )
                )
                continue
            }

            var currentCells: [StyledCell] = []
            var currentPlain = ""
            var currentWidth = 0
            var isFirst = true

            for cell in logical.cells {
                if !currentCells.isEmpty && currentWidth + cell.width > width {
                    result.append(
                        VisualLine(
                            logicalLine: logical.lineNumber,
                            isFirstSlice: isFirst,
                            cells: currentCells,
                            plainText: currentPlain
                        )
                    )
                    currentCells = []
                    currentPlain = ""
                    currentWidth = 0
                    isFirst = false
                }
                currentCells.append(cell)
                currentPlain.append(cell.character)
                currentWidth += cell.width
            }

            if !currentCells.isEmpty {
                result.append(
                    VisualLine(
                        logicalLine: logical.lineNumber,
                        isFirstSlice: isFirst,
                        cells: currentCells,
                        plainText: currentPlain
                    )
                )
            }
        }

        return result
    }

    private static func truncateDisplayWidth(_ text: String, maxWidth: Int) -> String {
        guard maxWidth > 0 else { return "" }
        var out = ""
        var used = 0
        for ch in text {
            let w = displayWidth(of: ch)
            if used + w > maxWidth {
                break
            }
            out.append(ch)
            used += w
        }
        return out
    }

    private static func sanitizeStatusText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(text.count)
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\u{1B}" {
                let next = text.index(after: idx)
                if next >= text.endIndex {
                    break
                }
                let indicator = text[next]
                if indicator == "[" {
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        if let ascii = text[j].asciiValue, ascii >= 0x40, ascii <= 0x7E {
                            j = text.index(after: j)
                            break
                        }
                        j = text.index(after: j)
                    }
                    idx = j
                    continue
                } else if indicator == "]" {
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        if text[j] == "\u{07}" {
                            j = text.index(after: j)
                            break
                        }
                        if text[j] == "\u{1B}" {
                            let afterEsc = text.index(after: j)
                            if afterEsc < text.endIndex && text[afterEsc] == "\\" {
                                j = text.index(after: afterEsc)
                                break
                            }
                        }
                        j = text.index(after: j)
                    }
                    idx = j
                    continue
                } else {
                    idx = text.index(after: next)
                    continue
                }
            }
            if ch == "\n" || ch == "\r" || ch == "\t" {
                out.append(" ")
            } else {
                let hasControl = ch.unicodeScalars.contains {
                    $0.value < 0x20 || $0.value == 0x7F || $0.properties.generalCategory == .control
                }
                if !hasControl {
                    out.append(ch)
                }
            }
            idx = text.index(after: idx)
        }
        return out
    }

    public static func displayWidth(of character: Character) -> Int {
        var hasBaseScalar = false
        var maxScalarWidth = 0
        for scalar in character.unicodeScalars {
            let v = scalar.value
            if v == 0x200D || (v >= 0xFE00 && v <= 0xFE0F) || (v >= 0xE0100 && v <= 0xE01EF) {
                continue
            }
            let cat = scalar.properties.generalCategory
            if cat == .nonspacingMark || cat == .enclosingMark || cat == .control {
                continue
            }
            hasBaseScalar = true
            let w = isWideScalar(v) ? 2 : 1
            if w > maxScalarWidth {
                maxScalarWidth = w
            }
        }
        return hasBaseScalar ? maxScalarWidth : 0
    }

    private static func isWideScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x1100...0x115F,
             0x2329...0x232A,
             0x2E80...0x303E,
             0x3040...0xA4CF,
             0xAC00...0xD7A3,
             0xF900...0xFAFF,
             0xFE10...0xFE19,
             0xFE30...0xFE6F,
             0xFF00...0xFF60,
             0xFFE0...0xFFE6,
             0x1F300...0x1FAFF,
             0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    private static let helpText: String = """
    VibeArbor Pager — Keybindings

      j / e / Enter / Down      Scroll forward 1 line
      k / y / Up                Scroll backward 1 line
      Space / f / PgDn          Scroll forward 1 page
      b / Alt+v / PgUp          Scroll backward 1 page
      d / Ctrl+D                Scroll forward 1/2 page
      u / Ctrl+U                Scroll backward 1/2 page
      g / < / Home              Go to first line (or Ng for line N)
      G / > / End               Go to last line (or NG for line N)
      Np / N%                   Go to N percent through file
      Left / Right              Scroll horizontally (when -S active)

      /pattern                  Search forward for pattern
      ?pattern                  Search backward for pattern
      n / N                     Repeat search forward / backward
      = / Ctrl+G                Show current line & position info
      r / Ctrl+L                Redraw screen
      h / H                     Toggle this help screen
      q / Q / Ctrl+C            Quit pager (or return from help)
    """
}
