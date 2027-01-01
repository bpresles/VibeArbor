import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("TerminalPagerEngineTests")
struct TerminalPagerEngineTests {
    private static func makeLines(_ count: Int, prefix: String = "line") -> String {
        (1...count).map { "\(prefix) \($0)" }.joined(separator: "\n") + "\n"
    }

    @Test("quitIfOneScreen prints inline and exits for short content")
    func shortOutputQuitIfOneScreen() {
        let req = ShellPagerRequest(
            content: "short 1\nshort 2\n",
            title: "git log",
            quitIfOneScreen: true
        )
        let engine = TerminalPagerEngine(request: req, cols: 80, rows: 10)
        let action = engine.start()
        #expect(action == .printInlineAndExit("short 1\nshort 2\n"))
    }

    @Test("multi-page starts at line 1 and navigates with j/k/Space/b/d/u/g/G/counts/arrows/PgUp/PgDn/Home/End")
    func navigationAndCounts() {
        let req = ShellPagerRequest(
            content: Self.makeLines(100),
            title: "notes.txt",
            quitIfOneScreen: true
        )
        let engine = TerminalPagerEngine(request: req, cols: 80, rows: 11) // bodyRows = 10
        guard case let .render(initialFrame) = engine.start() else {
            Issue.record("Expected initial render frame")
            return
        }
        #expect(initialFrame.contains("\u{1B}[?1049h"))
        #expect(engine.currentLogicalTopLine == 1)

        // j moves down 1
        _ = engine.handleInput([UInt8(ascii: "j")])
        #expect(engine.currentLogicalTopLine == 2)

        // k moves up 1
        _ = engine.handleInput([UInt8(ascii: "k")])
        #expect(engine.currentLogicalTopLine == 1)

        // 10j jumps down 10
        _ = engine.handleInput(Array("10j".utf8))
        #expect(engine.currentLogicalTopLine == 11)

        // 42g jumps to logical line 42
        _ = engine.handleInput(Array("42g".utf8))
        #expect(engine.currentLogicalTopLine == 42)

        // Home / g jumps to top
        _ = engine.handleInput([0x1B, 0x5B, 0x48])
        #expect(engine.currentLogicalTopLine == 1)

        // Space / PageDown advances 1 page (pageStepRows = 9)
        _ = engine.handleInput([UInt8(ascii: " ")])
        #expect(engine.currentLogicalTopLine == 10)
        _ = engine.handleInput([0x1B, 0x5B, 0x36, 0x7E]) // PgDn
        #expect(engine.currentLogicalTopLine == 19)

        // b / PageUp moves back 1 page
        _ = engine.handleInput([UInt8(ascii: "b")])
        #expect(engine.currentLogicalTopLine == 10)
        _ = engine.handleInput([0x1B, 0x5B, 0x35, 0x7E]) // PgUp
        #expect(engine.currentLogicalTopLine == 1)

        // d / u half page (5 rows)
        _ = engine.handleInput([UInt8(ascii: "d")])
        #expect(engine.currentLogicalTopLine == 6)
        _ = engine.handleInput([UInt8(ascii: "u")])
        #expect(engine.currentLogicalTopLine == 1)

        // Down / Up arrows
        _ = engine.handleInput([0x1B, 0x5B, 0x42])
        #expect(engine.currentLogicalTopLine == 2)
        _ = engine.handleInput([0x1B, 0x5B, 0x41])
        #expect(engine.currentLogicalTopLine == 1)

        // G / End jumps to bottom (line 91 for 100 lines & 10 bodyRows)
        _ = engine.handleInput([UInt8(ascii: "G")])
        #expect(engine.currentLogicalTopLine == 91)
        _ = engine.handleInput(Array("g".utf8))
        #expect(engine.currentLogicalTopLine == 1)
        _ = engine.handleInput([0x1B, 0x5B, 0x46]) // End
        #expect(engine.currentLogicalTopLine == 91)
    }

    @Test("ANSI-preserving wrapping, -S horizontal scroll, and -N line numbers")
    func ansiWrapChopAndLineNumbers() {
        let coloredLong = "\u{1B}[32m" + String(repeating: "A", count: 30) + "\u{1B}[m\n"
        let content = String(repeating: coloredLong, count: 10)

        // Wrapping preserves SGR on continuation lines
        let wrapReq = ShellPagerRequest(
            content: content,
            title: "wrap.txt",
            rawControlChars: true,
            showLineNumbers: true,
            chopLongLines: false
        )
        let wrapEngine = TerminalPagerEngine(request: wrapReq, cols: 20, rows: 6)
        guard case let .render(wrapFrame) = wrapEngine.start() else {
            Issue.record("Expected render")
            return
        }
        #expect(wrapEngine.visualLineCount > 10)
        #expect(wrapFrame.contains("\u{1B}[90m  1 \u{1B}[0m"))
        // Continuation line still has green SGR re-applied
        #expect(wrapFrame.contains("\u{1B}[2;1H    \u{1B}[32m"))

        // -S chops long lines and scrolls horizontally with Right/Left arrows
        let chopReq = ShellPagerRequest(
            content: "\u{1B}[31m" + "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" + "\u{1B}[m\n" + Self.makeLines(10),
            title: "chop.txt",
            rawControlChars: true,
            chopLongLines: true
        )
        let chopEngine = TerminalPagerEngine(request: chopReq, cols: 20, rows: 6)
        #expect(chopEngine.visualLineCount == 11)
        _ = chopEngine.start()
        guard case let .render(scrolledFrame) = chopEngine.handleInput([0x1B, 0x5B, 0x43]) else {
            Issue.record("Expected render on right arrow")
            return
        }
        #expect(chopEngine.currentHorizontalOffset > 0)
        #expect(scrolledFrame.contains("\u{1B}[31m"))
        _ = chopEngine.handleInput([0x1B, 0x5B, 0x44])
        #expect(chopEngine.currentHorizontalOffset == 0)
    }

    @Test("Search forward/backward, smart-case, ignore-case, UTF-8 accents, highlight, and not found")
    func searchBehaviors() {
        let lines = (1...30).map { idx -> String in
            switch idx {
            case 5: return "Café déjà vu"
            case 12: return "UPPERCASE Needle here"
            case 18: return "Another café à Paris"
            default: return "plain line \(idx)"
            }
        }.joined(separator: "\n") + "\n"

        // Smart-case (-i) with French UTF-8 accents
        let smartReq = ShellPagerRequest(content: lines, title: "utf8.txt", smartCase: true)
        let engine = TerminalPagerEngine(request: smartReq, cols: 40, rows: 8)
        _ = engine.start()

        // Forward search with lowercase UTF-8 `café` matches `Café` (case-insensitive) and highlights
        _ = engine.handleInput([UInt8(ascii: "/")])
        guard case let .render(searchFrame) = engine.handleInput(Array("café\r".utf8)) else {
            Issue.record("Expected search render")
            return
        }
        #expect(engine.currentLogicalTopLine == 5)
        #expect(searchFrame.contains("\u{1B}[7mCafé\u{1B}[27m"))

        // `n` goes to next match (line 18)
        _ = engine.handleInput([UInt8(ascii: "n")])
        #expect(engine.currentLogicalTopLine == 18)

        // `N` goes back to line 5
        _ = engine.handleInput([UInt8(ascii: "N")])
        #expect(engine.currentLogicalTopLine == 5)

        // Uppercase search under smart-case is case-sensitive: `NEEDLE` should not match `Needle`
        _ = engine.handleInput(Array("/NEEDLE\r".utf8))
        #expect(engine.currentTransientMessage == "Pattern not found")

        // Backward search `?`
        _ = engine.handleInput(Array("?déjà\r".utf8))
        #expect(engine.currentLogicalTopLine == 5)

        // Unconditional ignore-case (-I) matches `NEEDLE` against `Needle`
        let ignoreReq = ShellPagerRequest(content: lines, title: "ignore.txt", ignoreCase: true)
        let ignoreEngine = TerminalPagerEngine(request: ignoreReq, cols: 40, rows: 8)
        _ = ignoreEngine.start()
        _ = ignoreEngine.handleInput(Array("/NEEDLE\r".utf8))
        #expect(ignoreEngine.currentLogicalTopLine == 12)
    }

    @Test("Help toggle, q/Ctrl+C exit, more quitAtEOF, resize preservation, and status bar width bounds")
    func helpExitQuitAtEOFResizeAndStatusWidth() {
        let req = ShellPagerRequest(
            content: Self.makeLines(30, prefix: "very-long-title-content-line"),
            title: String(repeating: "long-title-", count: 10),
            quitAtEOF: true
        )
        let cols = 32
        let rows = 8
        let engine = TerminalPagerEngine(request: req, cols: cols, rows: rows)
        guard case let .render(frame) = engine.start() else {
            Issue.record("Expected render")
            return
        }

        // Bottom row must NEVER end with `\r\n` and status text must fit in `cols - 1`
        #expect(!frame.hasSuffix("\r\n"))
        #expect(!frame.hasSuffix("\n"))
        let bottomMarker = "\u{1B}[\(rows);1H\u{1B}[7m"
        if let range = frame.range(of: bottomMarker),
           let resetRange = frame.range(of: "\u{1B}[0m", range: range.upperBound..<frame.endIndex)
        {
            let statusText = String(frame[range.upperBound..<resetRange.lowerBound])
            let width = statusText.reduce(0) { $0 + TerminalPagerEngine.displayWidth(of: $1) }
            #expect(width <= cols - 1)
        } else {
            Issue.record("Missing bottom status row in frame")
        }

        // Resize preserves top logical line
        _ = engine.handleInput(Array("12g".utf8))
        #expect(engine.currentLogicalTopLine == 12)
        guard case .render = engine.resize(cols: 24, rows: 10) else {
            Issue.record("Expected resize render")
            return
        }
        #expect(engine.currentLogicalTopLine == 12)

        // Help toggle (`h` enters help, `q` returns to document, second `q` exits)
        _ = engine.handleInput([UInt8(ascii: "h")])
        #expect(engine.isShowingHelp == true)
        guard case .render = engine.handleInput([UInt8(ascii: "q")]) else {
            Issue.record("Expected q in help to return to document")
            return
        }
        #expect(engine.isShowingHelp == false)

        // `more` quitAtEOF: Space at bottom exits cleanly
        _ = engine.handleInput([UInt8(ascii: "G")])
        guard case let .exit(eofExit) = engine.handleInput([UInt8(ascii: " ")]) else {
            Issue.record("Expected quitAtEOF exit at bottom")
            return
        }
        #expect(eofExit.contains("\u{1B}[?1049l"))

        // Ctrl+C exits a fresh engine cleanly
        let engine2 = TerminalPagerEngine(
            request: ShellPagerRequest(content: Self.makeLines(30), noInit: true),
            cols: 40,
            rows: 10
        )
        _ = engine2.start()
        guard case let .exit(ctrlCExit) = engine2.handleInput([0x03]) else {
            Issue.record("Expected Ctrl+C exit")
            return
        }
        #expect(ctrlCExit == "\u{1B}[?25h\r\n")
    }

    @Test("Batched input preserves prior .render when followed by .none")
    func batchedInputPreservesRenderBeforeNone() {
        let engine = TerminalPagerEngine(
            request: ShellPagerRequest(content: Self.makeLines(50), title: "batch.txt"),
            cols: 40,
            rows: 10
        )
        _ = engine.start()

        // `j` produces `.render`, `1` produces `.none` and sets numericPrefix = 1
        guard case .render = engine.handleInput(Array("j1".utf8)) else {
            Issue.record("Expected .render for j1")
            return
        }
        #expect(engine.currentLogicalTopLine == 2)

        // Subsequent `j` uses numericPrefix == 1 (1 line down -> line 3); `2j` jumps 2 lines after `1`?
        // Actually `1` + `0` + `j` would be 10; `j` alone after `1` moves 1 line (line 3), let's verify `j` + `2` then `j` moves 2 lines!
        guard case .render = engine.handleInput(Array("j2".utf8)) else {
            Issue.record("Expected .render for j2")
            return
        }
        #expect(engine.currentLogicalTopLine == 3)
        guard case .render = engine.handleInput([UInt8(ascii: "j")]) else {
            Issue.record("Expected .render for j with prefix 2")
            return
        }
        #expect(engine.currentLogicalTopLine == 5)

        // `jz` where `z` is unbound `.none` must still return `.render`
        guard case .render = engine.handleInput(Array("jz".utf8)) else {
            Issue.record("Expected .render for jz")
            return
        }
        #expect(engine.currentLogicalTopLine == 6)
    }

    @Test("Unrecognized CSI and SS3 sequences are consumed silently without side effects")
    func unrecognizedEscapeSequencesIgnored() {
        let engine = TerminalPagerEngine(
            request: ShellPagerRequest(content: Self.makeLines(40), title: "esc.txt"),
            cols: 40,
            rows: 10
        )
        _ = engine.start()

        // Delete (\x1b[3~), Insert (\x1b[2~), Focus (\x1b[I), SGR mouse (\x1b[<0;10;5M), unknown SS3 (\x1bOP)
        for seq in [
            [0x1B, 0x5B, 0x33, 0x7E],
            [0x1B, 0x5B, 0x32, 0x7E],
            [0x1B, 0x5B, 0x49],
            Array("\u{1B}[<0;10;5M".utf8),
            [0x1B, 0x4F, 0x50],
        ] {
            let action = engine.handleInput(seq)
            #expect(action == .none)
            #expect(engine.currentLogicalTopLine == 1)
        }

        // Verify numericPrefix wasn't polluted by `3`, `2`, `0`, `10`, `5`: `j` moves exactly 1 line
        _ = engine.handleInput([UInt8(ascii: "j")])
        #expect(engine.currentLogicalTopLine == 2)
    }

    @Test("Control characters and ANSI escapes in title are stripped from status row")
    func statusRowSanitizesTitleControlChars() {
        let engine = TerminalPagerEngine(
            request: ShellPagerRequest(
                content: Self.makeLines(30),
                title: "\u{1B}[31mred\nline\rtitle"
            ),
            cols: 50,
            rows: 8
        )
        guard case let .render(frame) = engine.start() else {
            Issue.record("Expected render")
            return
        }
        let marker = "\u{1B}[8;1H\u{1B}[7m"
        guard let start = frame.range(of: marker),
              let end = frame.range(of: "\u{1B}[0m", range: start.upperBound..<frame.endIndex)
        else {
            Issue.record("Missing bottom status row")
            return
        }
        let statusText = String(frame[start.upperBound..<end.lowerBound])
        #expect(!statusText.contains("\u{1B}"))
        #expect(!statusText.contains("[31m"))
        #expect(!statusText.contains("\n"))
        #expect(!statusText.contains("\r"))
        #expect(statusText.contains("red line title"))
    }

    @Test("resize re-clamps horizontalOffset when chopped lines fit wider viewport")
    func resizeClampsHorizontalOffset() {
        let longLine = String(repeating: "X", count: 80) + "\n"
        let req = ShellPagerRequest(
            content: String(repeating: longLine, count: 15),
            title: "wide.txt",
            chopLongLines: true
        )
        let engine = TerminalPagerEngine(request: req, cols: 40, rows: 8)
        _ = engine.start()
        _ = engine.handleInput([0x1B, 0x5B, 0x43]) // Right arrow
        #expect(engine.currentHorizontalOffset > 0)

        guard case .render = engine.resize(cols: 120, rows: 8) else {
            Issue.record("Expected resize render")
            return
        }
        #expect(engine.currentHorizontalOffset == 0)
    }

    @Test("forceQuit exits directly from search prompt and help view")
    func forceQuitFromSearchAndHelp() {
        // From search prompt
        let e1 = TerminalPagerEngine(
            request: ShellPagerRequest(content: Self.makeLines(30), title: "s.txt"),
            cols: 40,
            rows: 10
        )
        _ = e1.start()
        _ = e1.handleInput(Array("/needle".utf8))
        guard case let .exit(exit1) = e1.forceQuit() else {
            Issue.record("Expected exit from search prompt")
            return
        }
        #expect(exit1 == "\u{1B}[?25h\u{1B}[?1049l")

        // From help view with noInit: true
        let e2 = TerminalPagerEngine(
            request: ShellPagerRequest(content: Self.makeLines(30), title: "h.txt", noInit: true),
            cols: 40,
            rows: 10
        )
        _ = e2.start()
        _ = e2.handleInput([UInt8(ascii: "h")])
        #expect(e2.isShowingHelp == true)
        guard case let .exit(exit2) = e2.forceQuit() else {
            Issue.record("Expected exit from help view")
            return
        }
        #expect(exit2 == "\u{1B}[?25h\r\n")
        #expect(e2.isShowingHelp == false)
    }
}
