import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("Editor Diagnostics & Multi-Language Completion Tests", .jsRuntimeGate)
struct EditorDiagnosticsAndCompletionTests {
    // MARK: - Mock JSModuleCompiling

    private final class MockOxcCompiler: JSModuleCompiling, @unchecked Sendable {
        let output: JSTransformOutput
        private(set) var lastMode: JSTransformMode?
        private(set) var lastFilename: String?

        init(output: JSTransformOutput) {
            self.output = output
        }

        func transform(
            source: String,
            filename: String,
            mode: JSTransformMode,
            jsxRuntime: String?,
            defineJSON: String?
        ) -> JSTransformOutput {
            lastMode = mode
            lastFilename = filename
            return output
        }

        func resolve(specifier: String, fromFile: String, options: JSResolveOptions) -> String? {
            nil
        }

        func prebundleDeps(options: PrebundleOptions) -> PrebundleReport {
            PrebundleReport(exitCode: 0)
        }
    }

    // MARK: - Part 1: TS/TSX Diagnostics & Fallback

    @Test("entry-server.tsx produces 0 diagnostics in pure-Swift fallback and with OXC mock")
    func entryServerTsxZeroDiagnostics() {
        let entryServerTSX = """
        import { StrictMode } from 'react';
        import { renderToString } from 'react-dom/server';
        import type { StaticRoute } from './routes';
        import { ssr } from './ssr';
        import { ContentContainerProvider } from './ContentContainerProvider';
        import { App } from './App';

        export function getSeoConfig(): { siteUrl: string; lastmod: string } {
          return {
            siteUrl: ssr.siteConfig.getSiteUrl(),
            lastmod: '2026-12-29',
          };
        }

        export function listPrerenderRoutes(): readonly StaticRoute[] {
          return ssr.routes;
        }

        export function renderStaticPage(
          pathname: string,
          siteUrl = ssr.siteConfig.getSiteUrl(),
        ): { headHtml: string; html: string } {
          const appHtml = renderToString(
            <StrictMode>
              <ContentContainerProvider container={ssr.app}>
                <App initialUrl={{ pathname, search: '' }} />
              </ContentContainerProvider>
            </StrictMode>,
          );
          return {
            headHtml: `<link rel="canonical" href="${siteUrl}${pathname}" />`,
            html: appHtml,
          };
        }
        """

        let fallbackService = TypeScriptDiagnosticsService()
        let fallbackDiags = fallbackService.analyze(
            filePath: "/workspace/src/entry-server.tsx",
            content: entryServerTSX
        )
        #expect(fallbackDiags.isEmpty)

        let mockOxc = MockOxcCompiler(output: JSTransformOutput(exitCode: 0, code: "", exportsJSON: "[]"))
        let oxcService = TypeScriptDiagnosticsService(moduleCompiler: mockOxc)
        let oxcDiags = oxcService.analyze(
            filePath: "/workspace/src/entry-server.tsx",
            content: entryServerTSX
        )
        #expect(oxcDiags.isEmpty)
        #expect(mockOxc.lastMode == .check)
        #expect(mockOxc.lastFilename == "/workspace/src/entry-server.tsx")
    }

    @Test("TypeScriptDiagnosticsService decodes OXC parser JSON diagnostics and severity levels")
    func oxcDiagnosticDecoding() {
        let jsonPayload = """
        [
          {
            "message": "Unexpected token",
            "severity": "error",
            "line": 14,
            "column": 22
          },
          {
            "message": "Deprecated syntax warning",
            "severity": "warning",
            "line": 18,
            "column": 5
          },
          {
            "message": "Consider removing unused label",
            "severity": "advice",
            "line": 21,
            "column": 3
          }
        ]
        """
        let mock = MockOxcCompiler(
            output: JSTransformOutput(
                exitCode: 1,
                code: "",
                error: "14:22 error: Unexpected token",
                exportsJSON: jsonPayload
            )
        )
        let service = TypeScriptDiagnosticsService(moduleCompiler: mock)
        let diags = service.analyze(filePath: "/workspace/src/broken.mts", content: "const x = ;")

        #expect(diags.count == 3)
        #expect(diags[0].source == "oxc-parser")
        #expect(diags[0].line == 14)
        #expect(diags[0].column == 22)
        #expect(diags[0].severity == .error)
        #expect(diags[0].message == "Unexpected token")

        #expect(diags[1].severity == .warning)
        #expect(diags[1].line == 18)
        #expect(diags[1].column == 5)

        #expect(diags[2].severity == .info)
        #expect(diags[2].line == 21)

        // Fallback to `output.error` if `exportsJSON` is absent
        let fallbackMock = MockOxcCompiler(
            output: JSTransformOutput(exitCode: 1, code: "", error: "Parse failure", exportsJSON: nil)
        )
        let fallbackDiags = TypeScriptDiagnosticsService(moduleCompiler: fallbackMock)
            .analyze(filePath: "/workspace/src/a.cts", content: "const =;")
        #expect(fallbackDiags.count == 1)
        #expect(fallbackDiags[0].source == "oxc-parser")
        #expect(fallbackDiags[0].message == "Parse failure")
        #expect(fallbackDiags[0].severity == .error)
    }

    // MARK: - Part 1: JSONC & YAML Diagnostics

    @Test("JSONC (tsconfig.json, bun.lock) allows comments and trailing commas while package.json stays strict")
    func jsoncAndStrictJSONDiagnostics() throws {
        let service = TypeScriptDiagnosticsService()

        let validTsconfig = """
        {
          // TypeScript compiler settings
          "compilerOptions": {
            /* Enable strict checking */
            "target": "ESNext",
            "jsx": "react-jsx",
            "strict": true,
          },
          "include": [
            "src",
          ],
        }
        """
        #expect(service.analyze(filePath: "/workspace/tsconfig.json", content: validTsconfig).isEmpty)
        #expect(service.analyze(filePath: "/workspace/tsconfig.app.json", content: validTsconfig).isEmpty)
        #expect(service.analyze(filePath: "/workspace/bun.lock", content: validTsconfig).isEmpty)

        let trailingCommaPackageJSON = """
        {
          "name": "app",
          "private": true,
        }
        """
        let pkgDiags = service.analyze(filePath: "/workspace/package.json", content: trailingCommaPackageJSON)
        let firstPkgDiag = try #require(pkgDiags.first)
        #expect(firstPkgDiag.severity == .error)
        #expect(firstPkgDiag.source == "json-parser")

        let syntaxErrorPackageJSON = """
        {
          "name": "app",
          "broken":
        }
        """
        let syntaxDiags = service.analyze(filePath: "/workspace/package.json", content: syntaxErrorPackageJSON)
        let firstSyntaxDiag = try #require(syntaxDiags.first)
        #expect(firstSyntaxDiag.severity == .error)
        #expect(firstSyntaxDiag.source == "json-parser")
    }

    @Test("YAML diagnostics allow GitHub Actions expressions, comments, and block scalars while catching tabs, quotes, and brackets")
    func yamlDiagnostics() {
        let service = TypeScriptDiagnosticsService()

        let validWorkflow = """
        # CI workflow
        name: CI
        on: [push, pull_request]
        jobs:
          build:
            runs-on: ubuntu-latest
            if: ${{ contains(github.event.labels, 'ci') }}
            steps:
              - name: Run build
                env:
                  SHA: "${{ github.sha }}"
                run: |
                  echo "Don't fail on 'quotes' or [brackets]"
                  	printf "tab inside block scalar is allowed"
        """
        #expect(service.analyze(filePath: "/workspace/.github/workflows/ci.yml", content: validWorkflow).isEmpty)

        let tabYAML = """
        name: CI
        jobs:
        \tbuild:
            runs-on: ubuntu-latest
        """
        let tabDiags = service.analyze(filePath: "/workspace/.github/workflows/ci.yml", content: tabYAML)
        #expect(tabDiags.contains(where: { $0.source == "yaml-scanner" && $0.line == 3 }))

        let brokenQuoteYAML = """
        name: "Unterminated
        on: push
        """
        let quoteDiags = service.analyze(filePath: "/workspace/config.yaml", content: brokenQuoteYAML)
        #expect(quoteDiags.contains(where: { $0.source == "yaml-scanner" && $0.line == 1 }))

        let brokenBracketYAML = """
        matrix: [1, 2
        """
        let bracketDiags = service.analyze(filePath: "/workspace/config.yaml", content: brokenBracketYAML)
        #expect(bracketDiags.contains(where: { $0.source == "yaml-scanner" && $0.line == 1 }))
    }

    // MARK: - Part 2: Multi-Language Context-Aware Completions

    @Test("TS/TSX completions handle console., document-inferred ssr., JSX <Sec without duplicating <, and className Tailwind")
    func tsAndTsxContextCompletions() {
        let service = TypeScriptDiagnosticsService()

        // 1. Built-in `console.` member access (even with empty member prefix)
        let consoleSrc = "console."
        let consoleRes = service.completionResult(
            in: consoleSrc,
            cursorUTF16Offset: (consoleSrc as NSString).length,
            filePath: "/workspace/src/app.ts"
        )
        #expect(consoleRes.replaceLengthUTF16 == 0)
        #expect(consoleRes.items.contains(where: { $0.label == "log" && $0.kind == "function" }))
        #expect(consoleRes.items.contains(where: { $0.label == "error" }))

        // 2. Document-inferred `ssr.` member access
        let ssrSrc = """
        const url = ssr.siteConfig.getSiteUrl();
        const app = ssr.app;
        const x = ssr.
        """
        let ssrRes = service.completionResult(
            in: ssrSrc,
            cursorUTF16Offset: (ssrSrc as NSString).length,
            filePath: "/workspace/src/entry.ts"
        )
        #expect(ssrRes.replaceLengthUTF16 == 0)
        #expect(ssrRes.items.contains(where: { $0.label == "siteConfig" }))
        #expect(ssrRes.items.contains(where: { $0.label == "app" }))

        // 3. JSX tag opening `<Sec` -> replaceLengthUTF16 excludes `<`!
        let jsxTagSrc = "export function Page() { return <Sec"
        let jsxTagRes = service.completionResult(
            in: jsxTagSrc,
            cursorUTF16Offset: (jsxTagSrc as NSString).length,
            filePath: "/workspace/src/Page.tsx"
        )
        #expect(jsxTagRes.replaceLengthUTF16 == 3)
        #expect(jsxTagRes.items.contains(where: { $0.label == "section" }))

        // 4. `className="flex-` -> Tailwind CSS utilities with hyphen-aware prefix
        let twSrc = #"<div className="flex-" />"#
        let twCursor = (#"<div className="flex-"# as NSString).length
        let twRes = service.completionResult(
            in: twSrc,
            cursorUTF16Offset: twCursor,
            filePath: "/workspace/src/Page.tsx"
        )
        #expect(twRes.replaceLengthUTF16 == 5)
        #expect(twRes.items.contains(where: { $0.label == "flex-col" }))
    }

    @Test("HTML, CSS, Markdown, JSON, YAML, TOML, and Shell completions return context-aware suggestions")
    func multiLanguageCompletions() {
        let service = TypeScriptDiagnosticsService()

        // HTML tag & attribute
        let htmlTag = "<div"
        let htmlTagRes = service.completionResult(
            in: htmlTag,
            cursorUTF16Offset: (htmlTag as NSString).length,
            filePath: "/workspace/index.html"
        )
        #expect(htmlTagRes.replaceLengthUTF16 == 3)
        #expect(htmlTagRes.items.contains(where: { $0.label == "div" }))

        let htmlAttr = "<button aria-"
        let htmlAttrRes = service.completionResult(
            in: htmlAttr,
            cursorUTF16Offset: (htmlAttr as NSString).length,
            filePath: "/workspace/index.html"
        )
        #expect(htmlAttrRes.replaceLengthUTF16 == 5)
        #expect(htmlAttrRes.items.contains(where: { $0.label == "aria-label" }))

        // CSS property, value after `:`, and `var(--`
        let cssProp = ".card { background-c"
        let cssPropRes = service.completionResult(
            in: cssProp,
            cursorUTF16Offset: (cssProp as NSString).length,
            filePath: "/workspace/styles.css"
        )
        #expect(cssPropRes.replaceLengthUTF16 == 12)
        #expect(cssPropRes.items.contains(where: { $0.label == "background-color" }))

        let cssVal = ".card { display: "
        let cssValRes = service.completionResult(
            in: cssVal,
            cursorUTF16Offset: (cssVal as NSString).length,
            filePath: "/workspace/styles.css"
        )
        #expect(cssValRes.replaceLengthUTF16 == 0)
        #expect(cssValRes.items.contains(where: { $0.label == "flex" }))
        #expect(cssValRes.items.contains(where: { $0.label == "grid" }))

        let cssVar = ":root { --accent-primary: #3b82f6; }\n.btn { color: var(--"
        let cssVarRes = service.completionResult(
            in: cssVar,
            cursorUTF16Offset: (cssVar as NSString).length,
            filePath: "/workspace/styles.css"
        )
        #expect(cssVarRes.replaceLengthUTF16 == 2)
        #expect(cssVarRes.items.contains(where: { $0.label == "--accent-primary" }))

        // Markdown alerts & code fences
        let mdAlert = "> [!"
        let mdAlertRes = service.completionResult(
            in: mdAlert,
            cursorUTF16Offset: (mdAlert as NSString).length,
            filePath: "/workspace/README.md"
        )
        #expect(mdAlertRes.replaceLengthUTF16 == 4)
        #expect(mdAlertRes.items.contains(where: { $0.label == "> [!NOTE]" }))

        let mdFence = "```"
        let mdFenceRes = service.completionResult(
            in: mdFence,
            cursorUTF16Offset: (mdFence as NSString).length,
            filePath: "/workspace/README.md"
        )
        #expect(mdFenceRes.replaceLengthUTF16 == 3)
        #expect(mdFenceRes.items.contains(where: { $0.label == "```ts" }))

        // JSON schema-aware
        let pkgJSON = "{\n  \"scr"
        let pkgRes = service.completionResult(
            in: pkgJSON,
            cursorUTF16Offset: (pkgJSON as NSString).length,
            filePath: "/workspace/package.json"
        )
        #expect(pkgRes.items.contains(where: { $0.label == "scripts" }))

        let tsConfig = "{\n  \"compilerOptions\": {\n    \"mod"
        let tsConfigRes = service.completionResult(
            in: tsConfig,
            cursorUTF16Offset: (tsConfig as NSString).length,
            filePath: "/workspace/tsconfig.json"
        )
        #expect(tsConfigRes.items.contains(where: { $0.label == "moduleResolution" }))

        // YAML GitHub Actions
        let yamlCI = "jobs:\n  build:\n    runs-"
        let yamlRes = service.completionResult(
            in: yamlCI,
            cursorUTF16Offset: (yamlCI as NSString).length,
            filePath: "/workspace/.github/workflows/ci.yml"
        )
        #expect(yamlRes.items.contains(where: { $0.label == "runs-on" }))

        // TOML & Shell
        let tomlRes = service.completionResult(
            in: "dep",
            cursorUTF16Offset: 3,
            filePath: "/workspace/Cargo.toml"
        )
        #expect(tomlRes.items.contains(where: { $0.label == "dependencies" }))

        let shellRes = service.completionResult(
            in: "exp",
            cursorUTF16Offset: 3,
            filePath: "/workspace/build.sh"
        )
        #expect(shellRes.items.contains(where: { $0.label == "export" }))
    }

    @Test("Workspace relative-import completion resolves sibling exports and blocks symlinks escaping workspaceRoot")
    func workspaceSiblingExportsAndSymlinkSandbox() throws {
        let service = TypeScriptDiagnosticsService()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-completion-\(UUID().uuidString)", isDirectory: true)
        let workspaceDir = tempRoot.appendingPathComponent("workspace", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let utilsFile = workspaceDir.appendingPathComponent("utils.ts")
        try """
        export function formatWorkspaceTitle(name: string): string {
          return name.trim();
        }
        export const WORKSPACE_VERSION = '1.0.0';
        """.write(to: utilsFile, atomically: true, encoding: .utf8)

        let secretOutside = outsideDir.appendingPathComponent("secret.ts")
        try "export function leakedOutsideSecret() { return 1; }\n"
            .write(to: secretOutside, atomically: true, encoding: .utf8)

        let escapeSymlink = workspaceDir.appendingPathComponent("escape.ts")
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: secretOutside)

        let appFile = workspaceDir.appendingPathComponent("app.ts")
        let appContent = """
        import { } from './utils';
        import { } from './escape';
        const title = formatW
        """
        let result = service.completionResult(
            in: appContent,
            cursorUTF16Offset: (appContent as NSString).length,
            filePath: appFile.path,
            workspaceRoot: workspaceDir.path
        )
        #expect(result.items.contains(where: { $0.label == "formatWorkspaceTitle" && $0.kind == "import" }))

        let leakedQuery = """
        import { } from './escape';
        leakedO
        """
        let escapedResult = service.completionResult(
            in: leakedQuery,
            cursorUTF16Offset: (leakedQuery as NSString).length,
            filePath: appFile.path,
            workspaceRoot: workspaceDir.path
        )
        #expect(!escapedResult.items.contains(where: { $0.label == "leakedOutsideSecret" }))
    }

    // MARK: - Edge Cases

    @Test("CSS var( without -- returns replaceLengthUTF16 == 0 and lists custom properties")
    func cssVarWithoutDashes() {
        let service = TypeScriptDiagnosticsService()
        let css = ":root { --accent-primary: #3b82f6; --surface-muted: #f4f4f5; }\n.btn { color: var("
        let result = service.completionResult(
            in: css,
            cursorUTF16Offset: (css as NSString).length,
            filePath: "/workspace/styles.css"
        )
        #expect(result.replaceLengthUTF16 == 0)
        #expect(result.items.contains(where: { $0.label == "--accent-primary" }))
        #expect(result.items.contains(where: { $0.label == "--surface-muted" }))
    }

    @Test("Completion replaceLengthUTF16 stays accurate with emoji surrogate pairs before caret")
    func completionUTF16WithEmojiSurrogatePairs() {
        let service = TypeScriptDiagnosticsService()
        let source = "// 🚀\nconst c"
        let result = service.completionResult(
            in: source,
            cursorUTF16Offset: (source as NSString).length,
            filePath: "/workspace/emoji.ts"
        )
        #expect(result.replaceLengthUTF16 == 1)
        #expect(result.items.contains(where: { $0.label == "const" && $0.kind == "keyword" }))
    }

    @Test("JSONC and strict JSON preserve comments and trailing commas inside string literals")
    func jsoncPreservesCommentsAndCommasInsideStringLiterals() {
        let service = TypeScriptDiagnosticsService()
        let jsonc = """
        {
          // Leading comment
          "url": "https://a.b/c, } /* keep */",
          "items": [
            "one",
          ],
        }
        """
        #expect(service.analyze(filePath: "/workspace/tsconfig.json", content: jsonc).isEmpty)

        let strictJson = """
        {
          "url": "https://a.b/c, } /* keep */"
        }
        """
        #expect(service.analyze(filePath: "/workspace/package.json", content: strictJson).isEmpty)
    }

    @Test("YAML allows multi-line flow arrays and multi-line quoted scalars")
    func yamlMultilineFlowAndQuotedScalars() {
        let service = TypeScriptDiagnosticsService()
        let yaml = """
        jobs:
          test:
            strategy:
              matrix: [
                "ubuntu-latest",
                "macos-latest"
              ]
            description: "line 1
              line 2"
        """
        #expect(service.analyze(filePath: "/workspace/.github/workflows/ci.yml", content: yaml).isEmpty)
    }
}
