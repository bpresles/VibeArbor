import Foundation

public enum TestReporterKind: String, Sendable, CaseIterable {
    case `default`
    case verbose
    case dot
    case json
    case junit
    case tap

    public init(rawOption: String?) {
        guard let raw = rawOption?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            self = .default
            return
        }
        self = TestReporterKind(rawValue: raw) ?? .default
    }
}

public enum TestCaseStatus: String, Sendable {
    case passed
    case failed
    case skipped
}

public struct TestCaseReport: Sendable, Equatable {
    public let name: String
    public let status: TestCaseStatus
    public let durationMs: Double
    public let error: String?

    public init(name: String, status: TestCaseStatus, durationMs: Double = 0, error: String? = nil) {
        self.name = name
        self.status = status
        self.durationMs = durationMs
        self.error = error
    }
}

public struct TestFileReport: Sendable, Equatable {
    public let filePath: String
    public let passCount: Int
    public let failCount: Int
    public let skipCount: Int
    public let durationMs: Double
    public let stdout: String
    public let stderr: String
    public let cases: [TestCaseReport]
    public let fileError: String?
    public let workerIndex: Int
    public let expectCallCount: Int

    public init(
        filePath: String,
        passCount: Int,
        failCount: Int,
        skipCount: Int,
        durationMs: Double,
        stdout: String,
        stderr: String,
        cases: [TestCaseReport],
        fileError: String? = nil,
        workerIndex: Int = 0,
        expectCallCount: Int = 0
    ) {
        self.filePath = filePath
        self.passCount = passCount
        self.failCount = failCount
        self.skipCount = skipCount
        self.durationMs = durationMs
        self.stdout = stdout
        self.stderr = stderr
        self.cases = cases
        self.fileError = fileError
        self.workerIndex = workerIndex
        self.expectCallCount = expectCallCount
    }
}

public struct TestRunReport: Sendable {
    public let files: [TestFileReport]
    public let totalDurationMs: Double
    public let snapshotSummary: SnapshotRunSummary
    public let cancelled: Bool

    public var totalPass: Int { files.reduce(0) { $0 + $1.passCount } }
    public var totalFail: Int { files.reduce(0) { $0 + $1.failCount } }
    public var totalSkip: Int { files.reduce(0) { $0 + $1.skipCount } }
    public var totalExpectCalls: Int { files.reduce(0) { $0 + $1.expectCallCount } }

    public init(
        files: [TestFileReport],
        totalDurationMs: Double,
        snapshotSummary: SnapshotRunSummary = SnapshotRunSummary(),
        cancelled: Bool = false
    ) {
        self.files = files
        self.totalDurationMs = totalDurationMs
        self.snapshotSummary = snapshotSummary
        self.cancelled = cancelled
    }
}

/// Formats test execution reports for `default`, `verbose`, `dot`, `json`, `junit`, and `tap`.
public enum TestReporter {
    public static func render(
        report: TestRunReport,
        kind: TestReporterKind,
        cwd: String
    ) -> (stdout: String, stderr: String) {
        switch kind {
        case .default:
            return renderDefault(report: report)
        case .verbose:
            return renderVerbose(report: report, cwd: cwd)
        case .dot:
            return renderDot(report: report, cwd: cwd)
        case .json:
            return renderJSON(report: report)
        case .junit:
            return renderJUnit(report: report, cwd: cwd)
        case .tap:
            return renderTAP(report: report)
        }
    }

    public static func renderStreamHeader(tool: String, cwd: String) -> String {
        switch tool.lowercased() {
        case "bun":
            return "\u{1B}[1mbun test \u{1B}[0m\u{1B}[2mv1.5.0 (vibearbor)\u{1B}[0m\n"
        case "vitest":
            return " RUN  v5.1.0 \(cwd)\n\n"
        default:
            return ""
        }
    }

    public static func renderStreamFile(
        _ file: TestFileReport,
        tool: String,
        kind: TestReporterKind,
        cwd: String
    ) -> String {
        let rel = relativePath(file.filePath, cwd: cwd)
        var out = ""
        if !file.stdout.isEmpty {
            out += file.stdout
        }
        if !file.stderr.isEmpty {
            out += file.stderr
        }

        if kind == .dot {
            for c in file.cases {
                switch c.status {
                case .passed: out += "\u{1B}[32m.\u{1B}[0m"
                case .failed: out += "\u{1B}[31mF\u{1B}[0m"
                case .skipped: out += "\u{1B}[33m-\u{1B}[0m"
                }
            }
            if file.fileError != nil {
                out += "\u{1B}[31mE\u{1B}[0m"
            }
            return out
        }

        switch tool.lowercased() {
        case "vitest":
            let totalCases = file.cases.count
            let durInt = Int(file.durationMs.rounded())
            if file.failCount > 0 || file.fileError != nil {
                out += " \u{1B}[31m❯\u{1B}[0m \(rel) (\(totalCases) test\(totalCases == 1 ? "" : "s") | \(file.failCount) failed) \(durInt)ms\n"
                for c in file.cases where c.status == .failed {
                    out += "   \u{1B}[31m×\u{1B}[0m \(c.name)\n"
                    if let err = c.error, !err.isEmpty {
                        out += "     \u{1B}[31m\(err)\u{1B}[0m\n"
                    }
                }
                if let err = file.fileError {
                    out += "   \u{1B}[31m\(err)\u{1B}[0m\n"
                }
            } else {
                out += " \u{1B}[32m✓\u{1B}[0m \(rel) (\(totalCases) test\(totalCases == 1 ? "" : "s")) \(durInt)ms\n"
                if kind == .verbose {
                    for c in file.cases {
                        let cDur = Int(c.durationMs.rounded())
                        switch c.status {
                        case .passed: out += "   \u{1B}[32m✓\u{1B}[0m \(c.name) \u{1B}[2m\(cDur)ms\u{1B}[0m\n"
                        case .skipped: out += "   \u{1B}[33m-\u{1B}[0m \(c.name) \u{1B}[2m(skipped)\u{1B}[0m\n"
                        case .failed: break
                        }
                    }
                }
            }
        case "jest":
            if file.failCount > 0 || file.fileError != nil {
                out += "\u{1B}[41m\u{1B}[30m FAIL \u{1B}[0m \(rel)\n"
                for c in file.cases where c.status == .failed {
                    out += "  \u{1B}[31m● \(c.name)\u{1B}[0m\n"
                    if let err = c.error, !err.isEmpty {
                        out += "    \(err)\n"
                    }
                }
                if let err = file.fileError {
                    out += "  \u{1B}[31m\(err)\u{1B}[0m\n"
                }
            } else {
                out += "\u{1B}[42m\u{1B}[30m PASS \u{1B}[0m \(rel)\n"
                if kind == .verbose {
                    for c in file.cases {
                        let cDur = Int(c.durationMs.rounded())
                        switch c.status {
                        case .passed: out += "  \u{1B}[32m✓\u{1B}[0m \(c.name) \u{1B}[2m(\(cDur)ms)\u{1B}[0m\n"
                        case .skipped: out += "  \u{1B}[33m○\u{1B}[0m skipped \(c.name)\n"
                        case .failed: break
                        }
                    }
                }
            }
        default: // bun
            out += "\n\(rel):\n"
            for c in file.cases {
                let durStr = formatDurationMs(c.durationMs)
                let formattedName: String
                if let sep = c.name.range(of: " > ", options: .backwards) {
                    let suitePart = String(c.name[..<sep.lowerBound])
                    let casePart = String(c.name[sep.upperBound...])
                    formattedName = "\(suitePart) \u{1B}[2m>\u{1B}[0m \u{1B}[1m\(casePart)\u{1B}[0m"
                } else {
                    formattedName = "\u{1B}[1m\(c.name)\u{1B}[0m"
                }
                switch c.status {
                case .passed:
                    out += "\u{1B}[32m✓\u{1B}[0m \(formattedName) \u{1B}[2m[\(durStr)]\u{1B}[0m\n"
                case .skipped:
                    out += "\u{1B}[33m-\u{1B}[0m \(formattedName) \u{1B}[2m(skipped)\u{1B}[0m\n"
                case .failed:
                    out += "\u{1B}[31m✗\u{1B}[0m \(formattedName) \u{1B}[2m[\(durStr)]\u{1B}[0m\n"
                    if let err = c.error, !err.isEmpty {
                        out += "  \u{1B}[31m\(err)\u{1B}[0m\n"
                    }
                }
            }
            if let err = file.fileError {
                out += "\u{1B}[31m✗\u{1B}[0m \(rel): \(err)\n"
            }
        }
        return out
    }

    public static func renderStreamSummary(
        report: TestRunReport,
        tool: String,
        kind: TestReporterKind
    ) -> String {
        var out = ""
        if kind == .dot {
            out += "\n"
        }
        let elapsed = formatDurationMs(report.totalDurationMs)
        let totalTests = report.totalPass + report.totalFail + report.totalSkip
        let passedSuites = report.files.filter { $0.failCount == 0 && $0.fileError == nil }.count
        let failedSuites = report.files.count - passedSuites

        switch tool.lowercased() {
        case "vitest":
            out += "\n Test Files  "
            if failedSuites > 0 {
                out += "\u{1B}[31m\(failedSuites) failed\u{1B}[0m | "
            }
            out += "\u{1B}[32m\(passedSuites) passed\u{1B}[0m (\(report.files.count))\n"
            out += "      Tests  "
            if report.totalFail > 0 {
                out += "\u{1B}[31m\(report.totalFail) failed\u{1B}[0m | "
            }
            if report.totalSkip > 0 {
                out += "\u{1B}[33m\(report.totalSkip) skipped\u{1B}[0m | "
            }
            out += "\u{1B}[32m\(report.totalPass) passed\u{1B}[0m (\(totalTests))\n"
            out += "   Duration  \(elapsed)\n"
        case "jest":
            out += "\nTest Suites: "
            if failedSuites > 0 {
                out += "\u{1B}[31m\(failedSuites) failed\u{1B}[0m, "
            }
            out += "\u{1B}[32m\(passedSuites) passed\u{1B}[0m, \(report.files.count) total\n"
            out += "Tests:       "
            if report.totalFail > 0 {
                out += "\u{1B}[31m\(report.totalFail) failed\u{1B}[0m, "
            }
            if report.totalSkip > 0 {
                out += "\u{1B}[33m\(report.totalSkip) skipped\u{1B}[0m, "
            }
            out += "\u{1B}[32m\(report.totalPass) passed\u{1B}[0m, \(totalTests) total\n"
            out += "Time:        \(elapsed)\n"
        default: // bun
            out += "\n\u{1B}[32m \(report.totalPass) pass\u{1B}[0m\n"
            if report.totalFail > 0 {
                out += "\u{1B}[31m \(report.totalFail) fail\u{1B}[0m\n"
            } else {
                out += "\u{1B}[2m \(report.totalFail) fail\u{1B}[0m\n"
            }
            if report.totalSkip > 0 {
                out += "\u{1B}[33m \(report.totalSkip) skip\u{1B}[0m\n"
            }
            out += " \(report.totalExpectCalls) expect() calls\n"
            out += "Ran \(totalTests) test\(totalTests == 1 ? "" : "s") across \(report.files.count) file(s). \u{1B}[2m[\u{1B}[1m\(elapsed)\u{1B}[0m\u{1B}[2m]\u{1B}[0m\n"
        }
        if let snapLine = formatSnapshotLine(report.snapshotSummary) {
            out += snapLine
        }
        if report.cancelled {
            out += "Test run cancelled.\n"
        }
        return out
    }

    private static func formatDurationMs(_ ms: Double) -> String {
        let clamped = max(0, ms)
        if clamped < 1000.0 {
            return String(format: "%.2fms", clamped)
        }
        return String(format: "%.2fs", clamped / 1000.0)
    }

    private static func renderDefault(report: TestRunReport) -> (stdout: String, stderr: String) {
        var stdout = ""
        var stderr = ""
        for file in report.files {
            stdout += file.stdout
            stderr += file.stderr
        }
        stdout += "\n \(report.totalPass) pass\n \(report.totalFail) fail\n"
        if report.totalSkip > 0 {
            stdout += " \(report.totalSkip) skip\n"
        }
        if let snapLine = formatSnapshotLine(report.snapshotSummary) {
            stdout += snapLine
        }
        return (stdout, stderr)
    }

    private static func renderVerbose(report: TestRunReport, cwd: String) -> (stdout: String, stderr: String) {
        var stdout = ""
        var stderr = ""
        for file in report.files {
            let rel = relativePath(file.filePath, cwd: cwd)
            let statusBadge = (file.failCount > 0 || file.fileError != nil) ? "FAIL" : "PASS"
            stdout += " \(statusBadge) \(rel) (\(Int(file.durationMs.rounded()))ms)\n"
            for c in file.cases {
                let dur = Int(c.durationMs.rounded())
                switch c.status {
                case .passed:
                    stdout += "   ✓ \(c.name) (\(dur)ms)\n"
                case .skipped:
                    stdout += "   ○ \(c.name) (skipped)\n"
                case .failed:
                    stdout += "   ✗ \(c.name) (\(dur)ms)\n"
                    if let err = c.error {
                        stderr += "✗ \(rel) > \(c.name): \(err)\n"
                    }
                }
            }
            if let fileErr = file.fileError {
                stderr += "✗ \(rel): \(fileErr)\n"
            }
        }
        stdout += "\n \(report.totalPass) pass\n \(report.totalFail) fail\n"
        if report.totalSkip > 0 {
            stdout += " \(report.totalSkip) skip\n"
        }
        if let snapLine = formatSnapshotLine(report.snapshotSummary) {
            stdout += snapLine
        }
        return (stdout, stderr)
    }

    private static func renderDot(report: TestRunReport, cwd: String) -> (stdout: String, stderr: String) {
        var dots = ""
        var stderr = ""
        for file in report.files {
            let rel = relativePath(file.filePath, cwd: cwd)
            for c in file.cases {
                switch c.status {
                case .passed: dots += "."
                case .failed:
                    dots += "F"
                    if let err = c.error {
                        stderr += "✗ \(rel) > \(c.name): \(err)\n"
                    }
                case .skipped: dots += "-"
                }
            }
            if let fileErr = file.fileError {
                dots += "E"
                stderr += "✗ \(rel): \(fileErr)\n"
            }
        }
        var stdout = dots.isEmpty ? "" : "\(dots)\n"
        stdout += "\n \(report.totalPass) pass\n \(report.totalFail) fail\n"
        if report.totalSkip > 0 {
            stdout += " \(report.totalSkip) skip\n"
        }
        if let snapLine = formatSnapshotLine(report.snapshotSummary) {
            stdout += snapLine
        }
        return (stdout, stderr)
    }

    private static func renderJSON(report: TestRunReport) -> (stdout: String, stderr: String) {
        let passedSuites = report.files.filter { $0.failCount == 0 && $0.fileError == nil }.count
        let failedSuites = report.files.count - passedSuites
        let totalTests = report.totalPass + report.totalFail + report.totalSkip

        let testResults: [[String: Any]] = report.files.map { file in
            let assertions: [[String: Any]] = file.cases.map { c in
                var entry: [String: Any] = [
                    "fullName": c.name,
                    "title": c.name,
                    "status": c.status.rawValue,
                    "duration": c.durationMs,
                ]
                if let err = c.error {
                    entry["failureMessages"] = [err]
                } else {
                    entry["failureMessages"] = [String]()
                }
                return entry
            }
            return [
                "name": file.filePath,
                "status": (file.failCount == 0 && file.fileError == nil) ? "passed" : "failed",
                "durationMs": file.durationMs,
                "message": file.fileError ?? "",
                "assertionResults": assertions,
            ]
        }

        let payload: [String: Any] = [
            "success": report.totalFail == 0 && !report.cancelled,
            "numTotalTestSuites": report.files.count,
            "numPassedTestSuites": passedSuites,
            "numFailedTestSuites": failedSuites,
            "numTotalTests": totalTests,
            "numPassedTests": report.totalPass,
            "numFailedTests": report.totalFail,
            "numPendingTests": report.totalSkip,
            "durationMs": report.totalDurationMs,
            "snapshot": [
                "matched": report.snapshotSummary.matched,
                "created": report.snapshotSummary.created,
                "updated": report.snapshotSummary.updated,
                "failed": report.snapshotSummary.failed,
            ],
            "testResults": testResults,
        ]

        let jsonStr: String
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8)
        {
            jsonStr = str + "\n"
        } else {
            jsonStr = "{}\n"
        }
        return (jsonStr, "")
    }

    private static func renderJUnit(report: TestRunReport, cwd: String) -> (stdout: String, stderr: String) {
        let totalTests = report.totalPass + report.totalFail + report.totalSkip
        let totalTimeSec = String(format: "%.3f", report.totalDurationMs / 1000.0)
        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<testsuites tests="\#(totalTests)" failures="\#(report.totalFail)" skipped="\#(report.totalSkip)" time="\#(totalTimeSec)">"#,
        ]

        for file in report.files {
            let suiteName = escapeXML(relativePath(file.filePath, cwd: cwd))
            let suiteTests = max(file.cases.count, file.fileError != nil ? 1 : 0)
            let suiteTimeSec = String(format: "%.3f", file.durationMs / 1000.0)
            lines.append(#"  <testsuite name="\#(suiteName)" tests="\#(suiteTests)" failures="\#(file.failCount)" skipped="\#(file.skipCount)" time="\#(suiteTimeSec)">"#)

            if let fileErr = file.fileError, file.cases.isEmpty {
                let escErr = escapeXML(fileErr)
                lines.append(#"    <testcase classname="\#(suiteName)" name="file load" time="\#(suiteTimeSec)">"#)
                lines.append(#"      <failure message="\#(escErr)">\#(escErr)</failure>"#)
                lines.append(#"    </testcase>"#)
            } else {
                for c in file.cases {
                    let tcName = escapeXML(c.name)
                    let tcTimeSec = String(format: "%.3f", c.durationMs / 1000.0)
                    switch c.status {
                    case .passed:
                        lines.append(#"    <testcase classname="\#(suiteName)" name="\#(tcName)" time="\#(tcTimeSec)"/>"#)
                    case .skipped:
                        lines.append(#"    <testcase classname="\#(suiteName)" name="\#(tcName)" time="\#(tcTimeSec)">"#)
                        lines.append(#"      <skipped/>"#)
                        lines.append(#"    </testcase>"#)
                    case .failed:
                        let escErr = escapeXML(c.error ?? "Test failed")
                        lines.append(#"    <testcase classname="\#(suiteName)" name="\#(tcName)" time="\#(tcTimeSec)">"#)
                        lines.append(#"      <failure message="\#(escErr)">\#(escErr)</failure>"#)
                        lines.append(#"    </testcase>"#)
                    }
                }
            }
            lines.append(#"  </testsuite>"#)
        }

        lines.append(#"</testsuites>"#)
        return (lines.joined(separator: "\n") + "\n", "")
    }

    private static func renderTAP(report: TestRunReport) -> (stdout: String, stderr: String) {
        var allCases: [(name: String, status: TestCaseStatus, error: String?)] = []
        for file in report.files {
            if let fileErr = file.fileError, file.cases.isEmpty {
                allCases.append((file.filePath, .failed, fileErr))
            } else {
                for c in file.cases {
                    allCases.append((c.name, c.status, c.error))
                }
            }
        }

        var lines: [String] = [
            "TAP version 13",
            "1..\(allCases.count)",
        ]
        for (idx, item) in allCases.enumerated() {
            let num = idx + 1
            let sanitized = item.name
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "#", with: "_")
            switch item.status {
            case .passed:
                lines.append("ok \(num) - \(sanitized)")
            case .skipped:
                lines.append("ok \(num) - \(sanitized) # SKIP")
            case .failed:
                lines.append("not ok \(num) - \(sanitized)")
                if let err = item.error, !err.isEmpty {
                    let msg = err.replacingOccurrences(of: "\n", with: " ")
                    lines.append("  ---")
                    lines.append("  message: \(msg)")
                    lines.append("  ...")
                }
            }
        }
        lines.append("# tests \(allCases.count)")
        lines.append("# pass \(report.totalPass)")
        lines.append("# fail \(report.totalFail)")
        if report.totalSkip > 0 {
            lines.append("# skip \(report.totalSkip)")
        }
        return (lines.joined(separator: "\n") + "\n", "")
    }

    // MARK: - Helpers

    public static func escapeXML(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                let v = scalar.value
                // Filter disallowed XML 1.0 control characters (keep \t, \n, \r)
                if v == 0x09 || v == 0x0A || v == 0x0D || (v >= 0x20 && v <= 0xD7FF) || (v >= 0xE000 && v <= 0xFFFD) || (v >= 0x10000 && v <= 0x10FFFF) {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    private static func formatSnapshotLine(_ snap: SnapshotRunSummary) -> String? {
        let total = snap.matched + snap.created + snap.updated + snap.failed
        guard total > 0 else { return nil }
        var parts: [String] = []
        if snap.created > 0 { parts.append("\(snap.created) created") }
        if snap.updated > 0 { parts.append("\(snap.updated) updated") }
        if snap.matched > 0 { parts.append("\(snap.matched) passed") }
        if snap.failed > 0 { parts.append("\(snap.failed) failed") }
        return " Snapshots: \(parts.joined(separator: ", "))\n"
    }

    private static func relativePath(_ path: String, cwd: String) -> String {
        let normCwd = (try? SandboxPolicy.normalize(cwd)) ?? cwd
        let normPath = (try? SandboxPolicy.normalize(path)) ?? path
        let prefix = normCwd.hasSuffix("/") ? normCwd : normCwd + "/"
        if normPath.hasPrefix(prefix) {
            return String(normPath.dropFirst(prefix.count))
        }
        return normPath
    }
}
