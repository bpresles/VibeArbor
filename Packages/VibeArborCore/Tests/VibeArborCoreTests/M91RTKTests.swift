import Foundation
import Testing
@testable import VibeArborCore

@Suite("M9.1 RTK Output Filter, Tool Limits & Preferences")
struct M91RTKTests {
    @Test("FallbackRTKOutputFilter strips ANSI CSI/OSC sequences and collapses carriage-return progress overwrites")
    func stripsANSIAndNormalizesCarriageReturns() {
        let filter = FallbackRTKOutputFilter()
        let raw = "\u{1B}[31merror\u{1B}[0m: \u{1B}]8;;https://vibearbor.app\u{07}link\u{1B}]8;;\u{07}\n"
            + "downloading 10%\rdownloading 50%\rdownloading 100%\n"
            + "done\n"

        let result = filter.compress(
            command: "bun install",
            output: raw,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: false
        )

        #expect(result.applied == true)
        #expect(!result.output.contains("\u{1B}"))
        #expect(result.output.contains("error: link\n"))
        #expect(!result.output.contains("downloading 10%"))
        #expect(!result.output.contains("downloading 50%"))
        #expect(result.output.contains("downloading 100%\n"))
        #expect(result.output.hasSuffix("done\n"))
        #expect(result.compressedChars < result.rawChars)
        #expect(result.estimatedTokensSaved == (result.rawChars - result.compressedChars) / 4)
    }

    @Test("FallbackRTKOutputFilter collapses consecutive duplicate lines and oversized blank runs")
    func collapsesConsecutiveDuplicateLines() {
        let filter = FallbackRTKOutputFilter()
        let repeatedLines = Array(repeating: "PASS packages/core/test.ts", count: 8).joined(separator: "\n")
        let raw = "Header\n\n\n\n" + repeatedLines + "\nFooter\n"

        let result = filter.compress(
            command: "bun test",
            output: raw,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: false
        )

        #expect(result.applied == true)
        #expect(result.output.contains("PASS packages/core/test.ts (repeated 8x)"))
        #expect(!result.output.contains("\n\n\n"))
        #expect(result.output.contains("Header\n\nPASS packages/core/test.ts (repeated 8x)\nFooter\n"))
        #expect(result.rule == "test")
    }

    @Test("FallbackRTKOutputFilter enforces UTF-8-safe 500 KB head+tail cap at 24_000 chars")
    func enforces500KBHeadTailCap() {
        let filter = FallbackRTKOutputFilter()
        let headMarker = "HEAD_START_🚀_MARKER\n"
        let tailMarker = "\nTAIL_END_日本語_MARKER"
        // Build >500 KB of distinct lines so duplicate collapsing does not shrink it below maxChars.
        var body = headMarker
        for index in 0..<12_000 {
            body += "line-\(index)-payload-αβγδ-0123456789-abcdef0123456789\n"
        }
        body += tailMarker
        #expect(body.utf8.count > 500_000)

        let result = filter.compress(
            command: "bash -lc 'cat huge.log'",
            output: body,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: false
        )

        #expect(result.applied == true)
        #expect(result.compressedChars <= RTKToolLimits.defaultMaxChars)
        #expect(result.output.count <= RTKToolLimits.defaultMaxChars)
        #expect(result.output.hasPrefix("HEAD_START_🚀_MARKER"))
        #expect(result.output.hasSuffix("TAIL_END_日本語_MARKER"))
        #expect(result.output.contains("...[RTK truncated "))
        #expect(result.output.contains("tokens]..."))
        #expect(result.estimatedTokensSaved > 100_000)
    }

    @Test("FallbackRTKOutputFilter respects isEnabled/setEnabled and forceEnable")
    func respectsEnabledToggleAndForceEnable() {
        let filter = FallbackRTKOutputFilter()
        #expect(filter.isEnabled() == true)

        let noisy = "\u{1B}[32mok\u{1B}[0m\n" + Array(repeating: "same-line", count: 5).joined(separator: "\n")
        filter.setEnabled(false)
        #expect(filter.isEnabled() == false)

        let bypassed = filter.compress(
            command: "git status",
            output: noisy,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: false
        )
        #expect(bypassed.applied == false)
        #expect(bypassed.rule == "disabled")
        #expect(bypassed.output == noisy)
        #expect(bypassed.estimatedTokensSaved == 0)
        #expect(filter.stats().commandsFiltered == 0)

        let forced = filter.compress(
            command: "git status",
            output: noisy,
            maxChars: RTKToolLimits.defaultMaxChars,
            forceEnable: true
        )
        #expect(forced.applied == true)
        #expect(forced.output.contains("same-line (repeated 5x)"))
        #expect(filter.stats().commandsFiltered == 1)

        filter.setEnabled(true)
        #expect(filter.isEnabled() == true)
    }

    @Test("FallbackRTKOutputFilter aggregates total and per-category stats accurately")
    func aggregatesStatsByCategory() {
        let filter = FallbackRTKOutputFilter()

        let gitInput = Array(repeating: "M  Sources/File.swift", count: 6).joined(separator: "\n")
        let searchInput = Array(repeating: "Sources/File.swift:10: match", count: 6).joined(separator: "\n")
        let otherInput = "plain short output"

        let r1 = filter.compress(command: "git status", output: gitInput, maxChars: RTKToolLimits.defaultMaxChars, forceEnable: false)
        let r2 = filter.compress(command: "grep match", output: searchInput, maxChars: RTKToolLimits.defaultMaxChars, forceEnable: false)
        let r3 = filter.compress(command: "varbor panes list", output: otherInput, maxChars: RTKToolLimits.defaultMaxChars, forceEnable: false)

        let snapshot = filter.stats()
        #expect(snapshot.enabled == true)
        #expect(snapshot.maxChars == RTKToolLimits.defaultMaxChars)
        #expect(snapshot.commandsFiltered == 3)
        #expect(snapshot.rawChars == r1.rawChars + r2.rawChars + r3.rawChars)
        #expect(snapshot.compressedChars == r1.compressedChars + r2.compressedChars + r3.compressedChars)
        #expect(snapshot.estimatedTokensSaved == r1.estimatedTokensSaved + r2.estimatedTokensSaved + r3.estimatedTokensSaved)
        #expect(snapshot.savingsPercent > 0.0)

        #expect(snapshot.categories["git"]?.commands == 1)
        #expect(snapshot.categories["git"]?.rawChars == r1.rawChars)
        #expect(snapshot.categories["search"]?.commands == 1)
        #expect(snapshot.categories["search"]?.rawChars == r2.rawChars)
        #expect(snapshot.categories["other"]?.commands == 1)
        #expect(snapshot.categories["other"]?.rawChars == r3.rawChars)
        #expect(snapshot.categories["test"]?.commands == 0)
    }

    @Test("RTKToolLimits uses 48_000 for read tools and 24_000 for bash/git/bun/varbor/grep/find")
    func toolLimitsByToolName() {
        #expect(RTKToolLimits.defaultMaxChars == 24_000)
        #expect(RTKToolLimits.readMaxChars == 48_000)

        #expect(RTKToolLimits.maxChars(forToolName: "read") == 48_000)
        #expect(RTKToolLimits.maxChars(forToolName: "read_file") == 48_000)
        #expect(RTKToolLimits.maxChars(forToolName: "readFile") == 48_000)
        #expect(RTKToolLimits.maxChars(forToolName: "hashline_read") == 48_000)

        #expect(RTKToolLimits.maxChars(forToolName: "bash") == 24_000)
        #expect(RTKToolLimits.maxChars(forToolName: "git") == 24_000)
        #expect(RTKToolLimits.maxChars(forToolName: "bun") == 24_000)
        #expect(RTKToolLimits.maxChars(forToolName: "varbor") == 24_000)
        #expect(RTKToolLimits.maxChars(forToolName: "grep") == 24_000)
        #expect(RTKToolLimits.maxChars(forToolName: "find") == 24_000)
    }

    @Test("RTKPreferences defaults to true and persists updates")
    func preferencesDefaultsToTrue() {
        let suiteName = "app.vibearbor.tests.rtk.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        #expect(RTKPreferences.enabledKey == "vibearbor.rtk.enabled")
        #expect(RTKPreferences.isEnabled(defaults: defaults) == true)

        RTKPreferences.setEnabled(false, defaults: defaults)
        #expect(RTKPreferences.isEnabled(defaults: defaults) == false)

        RTKPreferences.setEnabled(true, defaults: defaults)
        #expect(RTKPreferences.isEnabled(defaults: defaults) == true)
    }

    @Test("RTK DTOs decode from M9.1-A Rust FFI JSON schemas")
    func decodesFFIJSONSchemas() throws {
        let compressJSON = """
        {"output":"clean","rawChars":120,"compressedChars":5,"estimatedTokensSaved":28,"applied":true,"rule":"git-status"}
        """
        let decodedCompress = try JSONDecoder().decode(RTKCompressionResult.self, from: Data(compressJSON.utf8))
        #expect(decodedCompress == RTKCompressionResult(
            output: "clean",
            rawChars: 120,
            compressedChars: 5,
            estimatedTokensSaved: 28,
            applied: true,
            rule: "git-status"
        ))

        let statsJSON = """
        {
          "enabled": true,
          "maxChars": 24000,
          "commandsFiltered": 4,
          "rawChars": 10000,
          "compressedChars": 2500,
          "estimatedTokensSaved": 1875,
          "savingsPercent": 75.0,
          "categories": {
            "git": {
              "commands": 2,
              "rawChars": 6000,
              "compressedChars": 1500,
              "estimatedTokensSaved": 1125,
              "savingsPercent": 75.0
            }
          }
        }
        """
        let decodedStats = try JSONDecoder().decode(RTKStatsSnapshot.self, from: Data(statsJSON.utf8))
        #expect(decodedStats.enabled == true)
        #expect(decodedStats.maxChars == 24_000)
        #expect(decodedStats.commandsFiltered == 4)
        #expect(decodedStats.savingsPercent == 75.0)
        #expect(decodedStats.categories["git"]?.commands == 2)
        #expect(decodedStats.categories["git"]?.estimatedTokensSaved == 1125)
    }

    @Test("RTKToolLimits.truncatePreservingFormatting preserves trailing spaces, blank lines, and JSON verbatim over 48_000")
    func readTruncatePreservingFormatting() {
        let headSnippet = "{\n  \"formatted\": true,   \n\n\n  \"dup\": 1,\n  \"dup\": 1,\n  \"dup\": 1,\n"
        let tailSnippet = "\n  \"tailEmoji\": \"🧪\",\n  \"end\": true   \n}\n"

        // Under 48_000 chars: untouched verbatim.
        let small = headSnippet + String(repeating: "  \"k\": \"v\",  \n", count: 20) + tailSnippet
        #expect(small.count <= RTKToolLimits.readMaxChars)
        #expect(RTKToolLimits.truncatePreservingFormatting(small, maxChars: RTKToolLimits.readMaxChars) == small)

        // Over 48_000 chars: pure head+tail cap without collapsing blank lines, duplicate lines, trailing spaces, or JSON.
        var large = headSnippet
        for index in 0..<3_000 {
            large += "  \"item_\(index)\": \"value-\(index)\",   \n"
        }
        large += tailSnippet
        #expect(large.count > RTKToolLimits.readMaxChars)

        let truncated = RTKToolLimits.truncatePreservingFormatting(large, maxChars: RTKToolLimits.readMaxChars)
        #expect(truncated.count <= RTKToolLimits.readMaxChars)
        #expect(truncated.hasPrefix(headSnippet))
        #expect(truncated.hasSuffix(tailSnippet))
        #expect(truncated.contains("...[RTK truncated "))
        #expect(!truncated.contains("(repeated "))
    }

    @Test("RTKToolLimits.invokesRTKBuiltin detects rtk builtins across shell separators without false positives")
    func detectsRTKBuiltinInvocations() {
        #expect(RTKToolLimits.invokesRTKBuiltin("rtk") == true)
        #expect(RTKToolLimits.invokesRTKBuiltin("rtk status") == true)
        #expect(RTKToolLimits.invokesRTKBuiltin("rtk\toff") == true)
        #expect(RTKToolLimits.invokesRTKBuiltin("false||rtk off") == true)
        #expect(RTKToolLimits.invokesRTKBuiltin("(rtk gain)") == true)
        #expect(RTKToolLimits.invokesRTKBuiltin("cd /tmp && rtk reset") == true)
        #expect(RTKToolLimits.invokesRTKBuiltin("echo hi;rtk on") == true)

        #expect(RTKToolLimits.invokesRTKBuiltin("git status") == false)
        #expect(RTKToolLimits.invokesRTKBuiltin("myrtk status") == false)
        #expect(RTKToolLimits.invokesRTKBuiltin("rtk_helper --run") == false)
        #expect(RTKToolLimits.invokesRTKBuiltin("cat /tmp/rtk.log") == false)
    }
}
