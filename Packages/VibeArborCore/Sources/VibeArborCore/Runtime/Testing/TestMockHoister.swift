import Foundation
import VibeArborContracts

/// Pure-Swift AST/lexical hoisting fallback mirroring `Native/crates/vibearbor-runtime/src/test_hoist.rs`.
/// Used on macOS `swift test` (when `NoOpJSModuleCompiler` is active) and as a fallback when
/// `VibeArborRuntimeFullFFI` is unavailable.
public enum TestMockHoister {
    private enum StatementKind {
        case hoistedDecl(boundNames: [String])
        case hoistedMock
        case staticImport(specifier: String)
        case body
    }

    public static func hoistAndTransformToWorkerCJS(
        source: String,
        filename: String
    ) -> JSTransformOutput {
        _ = filename
        let tsStripped = FallbackScriptTransformer.stripTypeScriptSyntax(source)
        let statements = FallbackScriptTransformer.splitTopLevelStatements(tsStripped)

        var importStmts: [String] = []
        var hoistedDecls: [(statement: String, boundNames: [String])] = []
        var hoistedMocks: [String] = []
        var bodyParts: [String] = []
        var exportGetters: [(exported: String, expr: String)] = []
        var importBindings: [String: FallbackScriptTransformer.ImportBinding] = [:]
        var testRunnerBindings: Set<String> = []
        var unhoistedModuleBindings: Set<String> = []

        var needToESM = false
        var needExportStar = false
        var hasExports = false
        var impCounter = 0

        for stmt in statements {
            let trimmed = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                bodyParts.append(stmt)
                continue
            }

            // 1. Static ESM import
            if isImportStatement(trimmed),
               let parsed = FallbackScriptTransformer.parseImportStatement(trimmed, counter: &impCounter)
            {
                needToESM = needToESM || parsed.needsToESM
                importStmts.append(parsed.jsStatement)
                let specifier = extractImportSpecifier(from: trimmed)
                let isTestRunnerModule = specifier == "vitest" || specifier == "bun:test" || specifier == "@jest/globals"

                for (local, binding) in parsed.bindings {
                    importBindings[local] = binding
                    let importedName = binding.importedProp ?? local
                    if isTestRunnerModule && (importedName == "vi" || importedName == "jest" || importedName == "expect") {
                        testRunnerBindings.insert(local)
                    } else {
                        unhoistedModuleBindings.insert(local)
                    }
                }
                continue
            }

            // 2. Classify hoisted vs body
            switch classifyStatement(trimmed) {
            case let .hoistedDecl(boundNames):
                let unwrapped = stripLeadingExportKeyword(stmt)
                if trimmed.hasPrefix("export ") {
                    hasExports = true
                    for name in boundNames {
                        exportGetters.append((name, name))
                    }
                }
                hoistedDecls.append((unwrapped, boundNames))
                continue

            case .hoistedMock:
                hoistedMocks.append(stmt)
                continue

            case .staticImport:
                bodyParts.append(stmt)

            case .body:
                // Record unhoisted module-level bindings (`const`, `let`, `var`, `class`)
                for name in extractModuleBindingNames(from: trimmed) {
                    unhoistedModuleBindings.insert(name)
                }

                if isExportStatement(trimmed),
                   let parsed = FallbackScriptTransformer.parseExportStatement(stmt, trimmed: trimmed, counter: &impCounter)
                {
                    hasExports = true
                    needToESM = needToESM || parsed.needsToESM
                    needExportStar = needExportStar || parsed.needsExportStar
                    importStmts.append(contentsOf: parsed.importStmts)
                    exportGetters.append(contentsOf: parsed.getters)
                    if !parsed.bodyCode.isEmpty {
                        bodyParts.append(parsed.bodyCode)
                    }
                    continue
                }

                bodyParts.append(stmt)
            }
        }

        // 3. TDZ capture check across hoisted declarations (in order) and hoisted mocks
        var allowedHoisted: Set<String> = []
        for entry in hoistedDecls {
            if let badIdent = findUnhoistedCapture(
                in: entry.statement,
                unhoistedBindings: unhoistedModuleBindings,
                allowedHoisted: allowedHoisted,
                testRunnerBindings: testRunnerBindings,
                excludedLhsNames: Set(entry.boundNames)
            ) {
                return JSTransformOutput(
                    exitCode: 1,
                    code: "",
                    error: "ReferenceError: Cannot access '\(badIdent)' before initialization (mock factory is hoisted above imports)"
                )
            }
            for name in entry.boundNames {
                allowedHoisted.insert(name)
            }
        }

        for mockStmt in hoistedMocks {
            if let badIdent = findUnhoistedCapture(
                in: mockStmt,
                unhoistedBindings: unhoistedModuleBindings,
                allowedHoisted: allowedHoisted,
                testRunnerBindings: testRunnerBindings,
                excludedLhsNames: []
            ) {
                return JSTransformOutput(
                    exitCode: 1,
                    code: "",
                    error: "ReferenceError: Cannot access '\(badIdent)' before initialization (mock factory is hoisted above imports)"
                )
            }
        }

        // 4. Lower identifier references
        let hoistedImportBindings = importBindings.filter { !testRunnerBindings.contains($0.key) }

        let loweredHoistedDecls = hoistedDecls.map { entry -> String in
            let rewritten = hoistedImportBindings.isEmpty
                ? entry.statement
                : FallbackScriptTransformer.rewriteImportedIdentifiers(in: entry.statement, bindings: hoistedImportBindings)
            return FallbackScriptTransformer.rewriteDynamicImportsAndMeta(rewritten)
        }

        let loweredHoistedMocks = hoistedMocks.map { mockStmt -> String in
            let rewritten = hoistedImportBindings.isEmpty
                ? mockStmt
                : FallbackScriptTransformer.rewriteImportedIdentifiers(in: mockStmt, bindings: hoistedImportBindings)
            return FallbackScriptTransformer.rewriteDynamicImportsAndMeta(rewritten)
        }

        var bodyCode = bodyParts.joined()
        if !importBindings.isEmpty {
            bodyCode = FallbackScriptTransformer.rewriteImportedIdentifiers(in: bodyCode, bindings: importBindings)
        }
        bodyCode = FallbackScriptTransformer.rewriteDynamicImportsAndMeta(bodyCode)

        // 5. Assemble final output in exact order:
        //    helpers -> hoisted declarations -> mock registrations -> exports -> static requires -> remaining body
        var output: [String] = []
        if needToESM {
            output.append("""
            function __toESM(mod) {
              if (mod && mod.__esModule && Object.prototype.hasOwnProperty.call(mod, "default")) return mod;
              const ns = { __esModule: true, default: mod };
              if (mod && (typeof mod === "object" || typeof mod === "function")) {
                if (!Object.prototype.hasOwnProperty.call(ns, "__vaCjsTarget")) {
                  Object.defineProperty(ns, "__vaCjsTarget", { value: mod });
                }
                for (const k of Object.keys(mod)) {
                  if (k !== "default" && k !== "__esModule" && !Object.prototype.hasOwnProperty.call(ns, k)) {
                    Object.defineProperty(ns, k, { enumerable: true, configurable: true, get: () => mod[k], set: (v) => { mod[k] = v; } });
                  }
                }
              }
              return ns;
            }
            """)
        }
        if needExportStar {
            output.append("""
            function __exportStar(fromMod, toExports) {
              if (!fromMod || (typeof fromMod !== "object" && typeof fromMod !== "function")) return;
              for (const k of Object.keys(fromMod)) {
                if (k !== "default" && k !== "__esModule" && !Object.prototype.hasOwnProperty.call(toExports, k)) {
                  Object.defineProperty(toExports, k, { enumerable: true, configurable: true, get: () => fromMod[k] });
                }
              }
            }
            """)
        }

        output.append(contentsOf: loweredHoistedDecls)
        output.append(contentsOf: loweredHoistedMocks)
        if loweredHoistedMocks.contains(where: { Self.isAsyncMockFactory($0) }) {
            output.append("if (typeof globalThis.__vaFlushAsyncMocks === \"function\") await globalThis.__vaFlushAsyncMocks();")
        }

        if hasExports {
            output.append("Object.defineProperty(exports, \"__esModule\", { value: true });")
        }
        for (exported, rawExpr) in exportGetters {
            let resolvedExpr: String
            if let binding = importBindings[rawExpr] {
                resolvedExpr = FallbackScriptTransformer.bindingExpr(binding)
            } else {
                resolvedExpr = rawExpr
            }
            let keyLit = FallbackScriptTransformer.jsonStringLiteral(exported) ?? "\"\""
            output.append("Object.defineProperty(exports, \(keyLit), { enumerable: true, configurable: true, get: () => \(resolvedExpr) });")
        }

        output.append(contentsOf: importStmts)
        output.append(bodyCode)

        return JSTransformOutput(exitCode: 0, code: output.joined(separator: "\n"))
    }

    /// Hoists without converting ESM to CJS (used if `mode == .browserESM` with `hoistMocks: true`).
    public static func hoistESMOnly(source: String) -> JSTransformOutput {
        let statements = FallbackScriptTransformer.splitTopLevelStatements(source)
        var hoistedDecls: [(statement: String, boundNames: [String])] = []
        var hoistedMocks: [String] = []
        var imports: [String] = []
        var body: [String] = []
        var unhoistedBindings: Set<String> = []
        var testRunnerBindings: Set<String> = []
        var dummyCounter = 0

        for stmt in statements {
            let trimmed = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                body.append(stmt)
                continue
            }
            if isImportStatement(trimmed) {
                imports.append(stmt)
                if let parsed = FallbackScriptTransformer.parseImportStatement(trimmed, counter: &dummyCounter) {
                    let specifier = extractImportSpecifier(from: trimmed)
                    let isTestRunnerModule = specifier == "vitest" || specifier == "bun:test" || specifier == "@jest/globals"
                    for (local, binding) in parsed.bindings {
                        let importedName = binding.importedProp ?? local
                        if isTestRunnerModule && (importedName == "vi" || importedName == "jest" || importedName == "expect") {
                            testRunnerBindings.insert(local)
                        } else {
                            unhoistedBindings.insert(local)
                        }
                    }
                }
                continue
            }
            switch classifyStatement(trimmed) {
            case let .hoistedDecl(boundNames):
                hoistedDecls.append((stmt, boundNames))
            case .hoistedMock:
                hoistedMocks.append(stmt)
            case .staticImport:
                imports.append(stmt)
            case .body:
                for name in extractModuleBindingNames(from: trimmed) {
                    unhoistedBindings.insert(name)
                }
                body.append(stmt)
            }
        }

        var allowedHoisted: Set<String> = []
        for entry in hoistedDecls {
            if let badIdent = findUnhoistedCapture(
                in: entry.statement,
                unhoistedBindings: unhoistedBindings,
                allowedHoisted: allowedHoisted,
                testRunnerBindings: testRunnerBindings,
                excludedLhsNames: Set(entry.boundNames)
            ) {
                return JSTransformOutput(
                    exitCode: 1,
                    code: "",
                    error: "ReferenceError: Cannot access '\(badIdent)' before initialization (mock factory is hoisted above imports)"
                )
            }
            for name in entry.boundNames {
                allowedHoisted.insert(name)
            }
        }
        for mockStmt in hoistedMocks {
            if let badIdent = findUnhoistedCapture(
                in: mockStmt,
                unhoistedBindings: unhoistedBindings,
                allowedHoisted: allowedHoisted,
                testRunnerBindings: testRunnerBindings,
                excludedLhsNames: []
            ) {
                return JSTransformOutput(
                    exitCode: 1,
                    code: "",
                    error: "ReferenceError: Cannot access '\(badIdent)' before initialization (mock factory is hoisted above imports)"
                )
            }
        }

        let combined = (hoistedDecls.map(\.statement) + hoistedMocks + imports + body).joined(separator: "\n")
        return JSTransformOutput(exitCode: 0, code: combined)
    }

    // MARK: - Classification & Binding Extraction

    private static func isImportStatement(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("import"), trimmed.count > 6 else { return false }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: 6)
        let ch = trimmed[idx]
        return ch.isWhitespace || ch == "\"" || ch == "'" || ch == "{" || ch == "*"
    }

    private static func isExportStatement(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("export"), trimmed.count > 6 else { return false }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: 6)
        let ch = trimmed[idx]
        return ch.isWhitespace || ch == "{" || ch == "*"
    }

    private static func extractImportSpecifier(from trimmed: String) -> String? {
        if let m = FallbackScriptTransformer.matchRegex(#"from\s+["']([^"']+)["']\s*;?$"#, in: trimmed), m.count == 2 {
            return m[1]
        }
        if let m = FallbackScriptTransformer.matchRegex(#"^import\s+["']([^"']+)["']\s*;?$"#, in: trimmed), m.count == 2 {
            return m[1]
        }
        return nil
    }

    private static func stripLeadingExportKeyword(_ stmt: String) -> String {
        stmt.replacingOccurrences(of: #"^(\s*)export\s+"#, with: "$1", options: .regularExpression)
    }

    private static func classifyStatement(_ trimmed: String) -> StatementKind {
        let strippedExport = trimmed.replacingOccurrences(of: #"^export\s+"#, with: "", options: .regularExpression)

        // Variable declaration with `vi.hoisted(...)` / `jest.hoisted(...)` (optionally preceded by `await`)
        if let m = FallbackScriptTransformer.matchRegex(
            #"^(?:const|let|var)\s+([\s\S]+?)\s*=\s*(?:await\s+)?(?:vi|jest)\.hoisted\s*\("#,
            in: strippedExport
        ), m.count == 2 {
            let names = parseBindingPatternNames(m[1])
            return .hoistedDecl(boundNames: names)
        }

        // Bare `(await )?(vi|jest).hoisted(...)`
        if FallbackScriptTransformer.matchRegex(
            #"^(?:await\s+)?(?:vi|jest)\.hoisted\s*\("#,
            in: strippedExport
        ) != nil {
            return .hoistedDecl(boundNames: [])
        }

        // `(await )?(vi|jest).(mock|unmock)(...)` — explicitly NOT `doMock` / `doUnmock`
        if FallbackScriptTransformer.matchRegex(
            #"^(?:await\s+)?(?:vi|jest)\.(?:mock|unmock)\s*\("#,
            in: strippedExport
        ) != nil {
            return .hoistedMock
        }

        return .body
    }

    private static func parseBindingPatternNames(_ pattern: String) -> [String] {
        var trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
            trimmed = String(trimmed.dropFirst().dropLast())
            var names: [String] = []
            for rawPart in trimmed.split(separator: ",") {
                var item = rawPart.trimmingCharacters(in: .whitespacesAndNewlines)
                if item.hasPrefix("...") {
                    item = String(item.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                if let eqIdx = item.firstIndex(of: "=") {
                    item = String(item[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                }
                if let colonIdx = item.firstIndex(of: ":") {
                    item = String(item[item.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                }
                if FallbackScriptTransformer.isSimpleIdent(item) {
                    names.append(item)
                }
            }
            return names
        }
        if FallbackScriptTransformer.isSimpleIdent(trimmed) {
            return [trimmed]
        }
        return []
    }

    private static func extractModuleBindingNames(from trimmed: String) -> [String] {
        let strippedExport = trimmed.replacingOccurrences(of: #"^export\s+"#, with: "", options: .regularExpression)
        if let m = FallbackScriptTransformer.matchRegex(#"^(?:const|let|var)\s+([^=;\n]+?)(?:\s*=|;|$)"#, in: strippedExport),
           m.count == 2
        {
            return parseBindingPatternNames(m[1])
        }
        if let m = FallbackScriptTransformer.matchRegex(#"^class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: strippedExport),
           m.count == 2
        {
            return [m[1]]
        }
        return []
    }

    // MARK: - TDZ Capture Scanner

    private static func findUnhoistedCapture(
        in statement: String,
        unhoistedBindings: Set<String>,
        allowedHoisted: Set<String>,
        testRunnerBindings: Set<String>,
        excludedLhsNames: Set<String>
    ) -> String? {
        guard !unhoistedBindings.isEmpty else { return nil }

        // Only scan inside the call arguments `( ... )` of `hoisted(...)` / `mock(...)` / `unmock(...)`
        guard let callOpenIdx = findFirstHoistedCallParen(in: statement) else {
            return nil
        }

        let chars = Array(statement)
        let n = chars.count
        var localShadowed: Set<String> = collectInnerLocalDeclarations(chars: chars, from: callOpenIdx)
        for lhs in excludedLhsNames {
            localShadowed.insert(lhs)
        }

        var i = callOpenIdx + 1
        var prevNonWs: Character? = "("
        var templateInterpBraceDepths: [Int] = []

        func scanTemplateText(from startIdx: Int) -> Int {
            var k = startIdx
            while k < n {
                if chars[k] == "\\" {
                    k += 2
                    continue
                }
                if chars[k] == "$" && k + 1 < n && chars[k + 1] == "{" {
                    templateInterpBraceDepths.append(1)
                    prevNonWs = nil
                    return k + 2
                }
                if chars[k] == "`" {
                    prevNonWs = nil
                    return k + 1
                }
                k += 1
            }
            return n
        }

        while i < n {
            let c = chars[i]

            // Handle template literal entry and interpolation `${ ... }` exit
            if c == "`" {
                i = scanTemplateText(from: i + 1)
                continue
            }
            if !templateInterpBraceDepths.isEmpty {
                if c == "{" {
                    templateInterpBraceDepths[templateInterpBraceDepths.count - 1] += 1
                    prevNonWs = c
                    i += 1
                    continue
                }
                if c == "}" {
                    templateInterpBraceDepths[templateInterpBraceDepths.count - 1] -= 1
                    if templateInterpBraceDepths[templateInterpBraceDepths.count - 1] == 0 {
                        templateInterpBraceDepths.removeLast()
                        i = scanTemplateText(from: i + 1)
                        continue
                    }
                    prevNonWs = c
                    i += 1
                    continue
                }
            }

            if c != "`", let skipped = FallbackScriptTransformer.skipLiteralOrComment(chars, at: i) {
                prevNonWs = nil
                i = skipped
                continue
            }

            if FallbackScriptTransformer.isIdentStart(c) {
                var j = i + 1
                while j < n && FallbackScriptTransformer.isIdentCont(chars[j]) { j += 1 }
                let ident = String(chars[i..<j])

                let nextNonWsIdx = FallbackScriptTransformer.skipWhitespace(chars, from: j)
                let nextNonWs: Character? = nextNonWsIdx < n ? chars[nextNonWsIdx] : nil

                let isMemberProp = prevNonWs == "."
                let isObjKey = (prevNonWs == "{" || prevNonWs == ",") && nextNonWs == ":"
                let isDeclKeyword = ["const", "let", "var", "function", "class", "return", "typeof", "void", "await", "async", "new", "true", "false", "null", "undefined", "throw", "if", "else", "for", "while", "try", "catch", "finally"].contains(ident)

                if !isMemberProp && !isObjKey && !isDeclKeyword {
                    if unhoistedBindings.contains(ident)
                        && !allowedHoisted.contains(ident)
                        && !testRunnerBindings.contains(ident)
                        && !localShadowed.contains(ident)
                    {
                        return ident
                    }
                }

                prevNonWs = chars[j - 1]
                i = j
                continue
            }

            if !c.isWhitespace {
                prevNonWs = c
            }
            i += 1
        }
        return nil
    }

    private static func findFirstHoistedCallParen(in statement: String) -> Int? {
        let chars = Array(statement)
        let n = chars.count
        var i = 0
        while i < n {
            if let skipped = FallbackScriptTransformer.skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == "(" {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func stripCommentsAndStringsForDeclScan(_ chars: [Character], from start: Int) -> String {
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n - start)
        var i = start
        var templateDepths: [Int] = []

        func skipTplText(_ idx: Int) -> Int {
            var k = idx
            while k < n {
                if chars[k] == "\\" {
                    out.append(" ")
                    if k + 1 < n { out.append(" ") }
                    k += 2
                    continue
                }
                if chars[k] == "$" && k + 1 < n && chars[k + 1] == "{" {
                    templateDepths.append(1)
                    out.append(" ")
                    out.append(" ")
                    return k + 2
                }
                if chars[k] == "`" {
                    out.append(" ")
                    return k + 1
                }
                out.append(chars[k] == "\n" ? "\n" : " ")
                k += 1
            }
            return n
        }

        while i < n {
            let c = chars[i]
            if c == "`" {
                out.append(" ")
                i = skipTplText(i + 1)
                continue
            }
            if !templateDepths.isEmpty {
                if c == "{" {
                    templateDepths[templateDepths.count - 1] += 1
                    out.append(c)
                    i += 1
                    continue
                }
                if c == "}" {
                    templateDepths[templateDepths.count - 1] -= 1
                    if templateDepths[templateDepths.count - 1] == 0 {
                        templateDepths.removeLast()
                        out.append(" ")
                        i = skipTplText(i + 1)
                        continue
                    }
                    out.append(c)
                    i += 1
                    continue
                }
            }
            if c != "`", let skipped = FallbackScriptTransformer.skipLiteralOrComment(chars, at: i) {
                for p in i..<skipped {
                    out.append(chars[p] == "\n" ? "\n" : " ")
                }
                i = skipped
                continue
            }
            out.append(c)
            i += 1
        }
        return String(out)
    }

    private static func collectInnerLocalDeclarations(chars: [Character], from start: Int) -> Set<String> {
        var locals: Set<String> = []
        let slice = stripCommentsAndStringsForDeclScan(chars, from: start)
        let declPatterns = [
            #"\b(?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#,
            #"\bfunction\s+([A-Za-z_$][A-Za-z0-9_$]*)"#,
            #"\bcatch\s*\(\s*([A-Za-z_$][A-Za-z0-9_$]*)"#,
        ]
        for pattern in declPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = slice as NSString
                for match in regex.matches(in: slice, range: NSRange(location: 0, length: ns.length)) {
                    if match.numberOfRanges >= 2 {
                        locals.insert(ns.substring(with: match.range(at: 1)))
                    }
                }
            }
        }
        if let paramRegex = try? NSRegularExpression(pattern: #"\(([^()]*)\)\s*=>"#) {
            let ns = slice as NSString
            for match in paramRegex.matches(in: slice, range: NSRange(location: 0, length: ns.length)) {
                if match.numberOfRanges >= 2 {
                    let params = ns.substring(with: match.range(at: 1))
                    for part in params.split(separator: ",") {
                        let clean = part.trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: #"^\.\.\."#, with: "", options: .regularExpression)
                            .split(separator: "=").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                        if FallbackScriptTransformer.isSimpleIdent(clean) {
                            locals.insert(clean)
                        }
                    }
                }
            }
        }
        return locals
    }

    /// Inspects only the top-level 2nd argument of a `vi.mock(...)` / `jest.mock(...)` call
    /// so sync factories returning objects with `async` methods do not falsely trigger TLA.
    private static func isAsyncMockFactory(_ stmt: String) -> Bool {
        let chars = Array(stmt)
        guard let openParen = chars.firstIndex(of: "(") else { return false }
        let prefix = String(chars[..<openParen]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard prefix.hasSuffix("vi.mock") || prefix.hasSuffix("jest.mock") else { return false }

        var i = openParen + 1
        var parenDepth = 0
        var braceDepth = 0
        var bracketDepth = 0
        var quote: Character? = nil
        var escaped = false
        var commaIndex: Int? = nil

        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                }
                i += 1
                continue
            }
            if ch == "\"" || ch == "'" || ch == "`" {
                quote = ch
                i += 1
                continue
            }
            if ch == "(" { parenDepth += 1 }
            else if ch == ")" {
                if parenDepth == 0 && braceDepth == 0 && bracketDepth == 0 {
                    break
                }
                if parenDepth > 0 { parenDepth -= 1 }
            }
            else if ch == "{" { braceDepth += 1 }
            else if ch == "}" && braceDepth > 0 { braceDepth -= 1 }
            else if ch == "[" { bracketDepth += 1 }
            else if ch == "]" && bracketDepth > 0 { bracketDepth -= 1 }
            else if ch == "," && parenDepth == 0 && braceDepth == 0 && bracketDepth == 0 {
                commaIndex = i
                break
            }
            i += 1
        }

        guard let comma = commaIndex else { return false }
        var rest = String(chars[(comma + 1)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        while rest.hasPrefix("(") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard rest.hasPrefix("async") else { return false }
        let afterAsync = rest.dropFirst(5)
        guard let next = afterAsync.first else { return false }
        return next.isWhitespace || next == "(" || next.isLetter || next == "_" || next == "$"
    }
}
