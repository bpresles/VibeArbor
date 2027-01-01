#if DEBUG && os(iOS)
import Foundation
import OSLog
import UIKit
import VibeArborContracts
import VibeArborCore

@MainActor
struct UITestBootstrapContext {
    let appGroupContainer: AppGroupContainer
    let keychainStore: any KeychainStoring
    let preferencesStore: AppPreferencesStore
    let llmHTTPTransport: (any HTTPTransport)?
    let mockInlineAI: Bool
    let inlineAIHTTPTransport: (any HTTPTransport)?
}

enum UITestBootstrap {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "ui-test-bootstrap")
    private static let testModelSlug = "z-ai/glm-5.3-20260816:free"

    @MainActor
    static func prepareIfRequested() -> UITestBootstrapContext? {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--ui-testing") else {
            return nil
        }

        let container: AppGroupContainer
        let keychainStore: any KeychainStoring
        let preferencesStore: AppPreferencesStore

        if args.contains("--ui-testing-reset-state") {
            let fm = FileManager.default
            if let tempEntries = try? fm.contentsOfDirectory(
                at: fm.temporaryDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for entry in tempEntries where entry.lastPathComponent.hasPrefix("VibeArborUITest-") {
                    try? fm.removeItem(at: entry)
                }
            }
            let tempRoot = fm.temporaryDirectory
                .appendingPathComponent("VibeArborUITest-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            container = AppGroupContainer(rootURL: tempRoot)
            _ = try? container.prepareDirectoryLayout()

            let suiteName = "app.vibearbor.uitest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName) ?? UserDefaults.standard
            defaults.removePersistentDomain(forName: suiteName)
            preferencesStore = AppPreferencesStore(defaults: defaults)
            keychainStore = InMemoryKeychainStore()
            NativeGitService.configureKnownHostsPath(appGroupContainer: container)
        } else {
            container = AppGroupContainer()
            _ = try? container.prepareDirectoryLayout()
            preferencesStore = AppPreferencesStore()
            keychainStore = SecurityKeychainStore()
            NativeGitService.configureKnownHostsPathIfNeeded()
        }

        if args.contains("--ui-testing-seed-demo-repo") {
            preferencesStore.gitUserName = "VibeArbor Tester"
            preferencesStore.gitUserEmail = "tester@vibearbor.test"
            seedDemoRepository(in: container)
        }

        var transport: (any HTTPTransport)?
        let providerStore = LLMProviderStore(keychain: keychainStore, appGroupContainer: container)

        if args.contains("--ui-testing-mock-llm") {
            transport = MockUITestHTTPTransport()
            let mockID = UUID()
            let mockProvider = LLMProviderConfig(
                id: mockID,
                kind: .openRouter,
                displayName: "OpenRouter",
                baseURL: LLMProviderConfig.defaultBaseURL(for: .openRouter),
                defaultModel: testModelSlug,
                isLANEndpoint: false,
                keychainTag: "\(LLMProviderStore.keyTagPrefix)\(mockID.uuidString)"
            )
            do {
                _ = try providerStore.saveProvider(
                    mockProvider,
                    apiKey: "sk-or-uitest-mock",
                    requireBiometrics: false
                )
            } catch {
                logger.error("Failed to seed mock OpenRouter provider: \(error.localizedDescription, privacy: .public)")
            }
            if !args.contains("--ui-testing-require-ai-consent") {
                preferencesStore.grantCloudAIConsent(forHost: "openrouter.ai")
            }
        }

        if args.contains("--ui-testing-seed-openrouter") {
            let env = ProcessInfo.processInfo.environment
            let rawKey = env["VIBEARBOR_UITEST_OPENROUTER_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawModel = env["VIBEARBOR_UITEST_MODEL_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let modelID = rawModel.isEmpty ? testModelSlug : rawModel
            if !rawKey.isEmpty {
                let liveID = UUID()
                let liveProvider = LLMProviderConfig(
                    id: liveID,
                    kind: .openRouter,
                    displayName: "OpenRouter",
                    baseURL: LLMProviderConfig.defaultBaseURL(for: .openRouter),
                    defaultModel: modelID,
                    isLANEndpoint: false,
                    keychainTag: "\(LLMProviderStore.keyTagPrefix)\(liveID.uuidString)"
                )
                do {
                    _ = try providerStore.saveProvider(
                        liveProvider,
                        apiKey: rawKey,
                        requireBiometrics: false
                    )
                } catch {
                    logger.error("Failed to seed OpenRouter provider: \(error.localizedDescription, privacy: .public)")
                }
                if !args.contains("--ui-testing-require-ai-consent") {
                    preferencesStore.grantCloudAIConsent(forHost: "openrouter.ai")
                }
            }
        }

        let mockInlineAI = args.contains("--ui-testing-mock-copilot")
        if mockInlineAI {
            let inlineID = UUID()
            let inlineProvider = LLMProviderConfig(
                id: inlineID,
                kind: .openAI,
                displayName: "Mock OpenAI",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-4o-mini",
                isLANEndpoint: false,
                keychainTag: "\(LLMProviderStore.keyTagPrefix)\(inlineID.uuidString)"
            )
            do {
                _ = try providerStore.saveProvider(
                    inlineProvider,
                    apiKey: "sk-mock-inline-test",
                    requireBiometrics: false
                )
            } catch {
                logger.error("Failed to seed mock inline AI provider: \(error.localizedDescription, privacy: .public)")
            }
            if !args.contains("--ui-testing-require-ai-consent") {
                preferencesStore.grantCloudAIConsent(forHost: "api.openai.com")
            }
        }
        let inlineAIHTTPTransport: (any HTTPTransport)? = mockInlineAI ? MockInlineAIHTTPTransport() : nil

        return UITestBootstrapContext(
            appGroupContainer: container,
            keychainStore: keychainStore,
            preferencesStore: preferencesStore,
            llmHTTPTransport: transport,
            mockInlineAI: mockInlineAI,
            inlineAIHTTPTransport: inlineAIHTTPTransport
        )
    }

    // MARK: - Demo Repository Seeding

    private static func seedDemoRepository(in container: AppGroupContainer) {
        do {
            let layout = try container.prepareDirectoryLayout()
            let demoRepoURL = layout.repos.appendingPathComponent("demo-app", isDirectory: true)
            let remotesDir = layout.internalRoot.appendingPathComponent("uitest-remotes", isDirectory: true)
            let bareRemoteURL = remotesDir.appendingPathComponent("demo-app.git", isDirectory: true)

            let fm = FileManager.default
            try? fm.removeItem(at: demoRepoURL)
            try? fm.removeItem(at: bareRemoteURL)
            try fm.createDirectory(at: remotesDir, withIntermediateDirectories: true)

            try writeDemoFixtureFiles(at: demoRepoURL)

            let git = NativeGitService()
            let bareInit = git.runCLI(
                argv: ["init", "--bare", "-b", "main", bareRemoteURL.path],
                cwd: remotesDir.path
            )
            if bareInit.exitCode != 0 {
                logger.error("Failed to init bare remote: \(bareInit.stderr, privacy: .public)")
            }

            let repoInit = git.runCLI(argv: ["init", "-b", "main", demoRepoURL.path], cwd: layout.repos.path)
            if repoInit.exitCode != 0 {
                logger.error("Failed to init demo-app: \(repoInit.stderr, privacy: .public)")
            }

            let addOut = git.runCLI(argv: ["add", "-A"], cwd: demoRepoURL.path)
            if addOut.exitCode != 0 {
                logger.error("Failed to stage demo-app files: \(addOut.stderr, privacy: .public)")
            }

            let commitArgv = GitIdentityInjector.injectIfNeeded(
                argv: ["commit", "-m", "Initial demo-app commit"],
                repoPath: demoRepoURL.path,
                userName: "VibeArbor Tester",
                userEmail: "tester@vibearbor.test"
            )
            let commitOut = git.runCLI(argv: commitArgv, cwd: demoRepoURL.path)
            if commitOut.exitCode != 0 {
                logger.error("Failed to commit demo-app: \(commitOut.stderr, privacy: .public)")
            }

            let remoteURI = "file://\(bareRemoteURL.path)"
            let remoteAddOut = git.runCLI(argv: ["remote", "add", "origin", remoteURI], cwd: demoRepoURL.path)
            if remoteAddOut.exitCode != 0 {
                logger.error("Failed to add origin remote: \(remoteAddOut.stderr, privacy: .public)")
            }

            let pushOut = git.runCLI(argv: ["push", "-u", "origin", "main"], cwd: demoRepoURL.path)
            if pushOut.exitCode != 0 {
                logger.error("Failed to push demo-app main: \(pushOut.stderr, privacy: .public)")
            }
        } catch {
            logger.error("seedDemoRepository failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func writeDemoFixtureFiles(at root: URL) throws {
        let fm = FileManager.default
        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let testsDir = root.appendingPathComponent("tests", isDirectory: true)
        let apiDir = root.appendingPathComponent("api", isDirectory: true)
        let assetsDir = root.appendingPathComponent("assets", isDirectory: true)
        let reactDir = root.appendingPathComponent("node_modules/react", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: testsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: apiDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: reactDir, withIntermediateDirectories: true)

        try """
        {
          "name": "demo-app",
          "private": true,
          "version": "1.0.0",
          "type": "module",
          "scripts": {
            "dev": "bun --bun vite",
            "test": "bun test"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        try """
        {
          "compilerOptions": {
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "jsx": "react-jsx",
            "strict": true,
            "noEmit": true
          }
        }
        """.write(to: root.appendingPathComponent("tsconfig.json"), atomically: true, encoding: .utf8)

        try "M8_SMOKE_SECRET=super-secret-value\n".write(
            to: root.appendingPathComponent(".env"),
            atomically: true,
            encoding: .utf8
        )

        try """
        node_modules/
        """.write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)

        try """
        {
          "name": "react",
          "version": "19.0.0",
          "exports": {
            ".": "./index.js",
            "./jsx-runtime": "./jsx-runtime.js"
          }
        }
        """.write(to: reactDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let miniReactIndexJS = """
        let _rootEl = null;
        let _rootComp = null;
        let _states = [];
        let _hookIdx = 0;

        function _render() {
          if (!_rootEl || !_rootComp) return;
          _hookIdx = 0;
          const vnode = _rootComp();
          _rootEl.innerHTML = "";
          _rootEl.appendChild(_createDOM(vnode));
        }

        function _createDOM(vnode) {
          if (vnode === null || vnode === undefined || typeof vnode === "boolean") {
            return document.createTextNode("");
          }
          if (typeof vnode === "string" || typeof vnode === "number") {
            return document.createTextNode(String(vnode));
          }
          if (Array.isArray(vnode)) {
            const frag = document.createDocumentFragment();
            for (const item of vnode) frag.appendChild(_createDOM(item));
            return frag;
          }
          if (typeof vnode.type === "function") {
            return _createDOM(vnode.type(vnode.props || {}));
          }
          const el = document.createElement(vnode.type);
          const props = vnode.props || {};
          for (const [k, v] of Object.entries(props)) {
            if (k === "children" || k === "key" || k === "ref") continue;
            if (k === "className") {
              el.setAttribute("class", String(v));
            } else if (k.startsWith("on") && typeof v === "function") {
              el.addEventListener(k.slice(2).toLowerCase(), v);
            } else if (v !== undefined && v !== null) {
              el.setAttribute(k, String(v));
            }
          }
          if (props.children !== undefined) {
            el.appendChild(_createDOM(props.children));
          }
          return el;
        }

        export function useState(initial) {
          const idx = _hookIdx++;
          if (!(idx in _states)) {
            _states[idx] = typeof initial === "function" ? initial() : initial;
          }
          const setState = (next) => {
            _states[idx] = typeof next === "function" ? next(_states[idx]) : next;
            _render();
          };
          return [_states[idx], setState];
        }

        export function mount(rootEl, comp) {
          _rootEl = rootEl;
          _rootComp = comp;
          _states = [];
          _render();
        }
        """
        try miniReactIndexJS.write(to: reactDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        let jsxRuntimeJS = """
        export function jsx(type, props, key) {
          return { type, props: props || {}, key };
        }
        export const jsxs = jsx;
        export const Fragment = (props) => props.children;
        """
        try jsxRuntimeJS.write(to: reactDir.appendingPathComponent("jsx-runtime.js"), atomically: true, encoding: .utf8)

        try """
        <!doctype html>
        <html lang="en">
          <head>
            <meta charset="UTF-8" />
            <title>VibeArbor Demo App</title>
          </head>
          <body>
            <div id="root"></div>
            <script type="module" src="/src/main.tsx"></script>
          </body>
        </html>
        """.write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        try """
        @import 'tailwindcss';
        @theme {
          --color-brand: #1e3a5f;
        }
        """.write(to: srcDir.appendingPathComponent("index.css"), atomically: true, encoding: .utf8)

        try """
        import { useState } from "react";

        export function App() {
          const [count, setCount] = useState(0);
          return (
            <main id="brand-box" className="bg-brand text-white p-4">
              <h1>VibeArbor M8 Smoke</h1>
              <button id="counter-btn" onClick={() => setCount((c: number) => c + 1)}>
                Count: {count}
              </button>
            </main>
          );
        }
        """.write(to: srcDir.appendingPathComponent("App.tsx"), atomically: true, encoding: .utf8)

        try "export const   answer:number=42;\n".write(
            to: srcDir.appendingPathComponent("unformatted.ts"),
            atomically: true,
            encoding: .utf8
        )

        try """
        import "./index.css";
        import { mount } from "react";
        import { App } from "./App";

        const root = document.getElementById("root");
        if (root) {
          mount(root, App);
        }
        """.write(to: srcDir.appendingPathComponent("main.tsx"), atomically: true, encoding: .utf8)

        try """
        import { describe, expect, test } from "vitest";

        describe("async vitest shim", () => {
          test("resolves async computation", async () => {
            const value = await Promise.resolve(21 * 2);
            expect(value).toBe(42);
          });
        });
        """.write(to: testsDir.appendingPathComponent("async.vitest.test.ts"), atomically: true, encoding: .utf8)

        try """
        import { describe, expect, test } from "bun:test";
        import { Database } from "bun:sqlite";

        describe("bun:sqlite transaction & authorizer", () => {
          test("commits transaction and blocks ATTACH DATABASE", () => {
            const db = new Database(":memory:");
            db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);");
            const insertMany = db.transaction((names: string[]) => {
              const stmt = db.prepare("INSERT INTO items (name) VALUES (?)");
              for (const name of names) {
                stmt.run(name);
              }
            });
            insertMany(["alpha", "beta"]);
            const row = db.query("SELECT COUNT(*) AS cnt FROM items").get() as { cnt: number };
            expect(row.cnt).toBe(2);

            let attachDenied = false;
            try {
              db.exec("ATTACH DATABASE ':memory:' AS evil");
            } catch (_err) {
              attachDenied = true;
            }
            expect(attachDenied).toBe(true);
            db.close();
          });
        });
        """.write(to: testsDir.appendingPathComponent("sqlite.bun.test.ts"), atomically: true, encoding: .utf8)

        try """
        export function GET() {
          return { ok: true, endpoint: "m8-smoke-api" };
        }
        """.write(to: apiDir.appendingPathComponent("hello.ts"), atomically: true, encoding: .utf8)

        let pngFormat = UIGraphicsImageRendererFormat()
        pngFormat.scale = 1.0
        pngFormat.opaque = false
        let pngRenderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: pngFormat)
        let pngData = pngRenderer.pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 4, y: 4, width: 56, height: 56))
            UIColor.systemOrange.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 16, y: 16, width: 32, height: 32))
        }
        try pngData.write(to: assetsDir.appendingPathComponent("sample.png"), options: .atomic)

        try """
        <svg xmlns="http://www.w3.org/2000/svg" width="120" height="80" viewBox="0 0 120 80">
          <rect x="4" y="4" width="112" height="72" rx="12" fill="#1e3a5f"/>
          <circle cx="40" cy="40" r="18" fill="#38bdf8"/>
          <rect x="68" y="26" width="32" height="28" rx="6" fill="#f59e0b"/>
        </svg>
        """.write(to: assetsDir.appendingPathComponent("logo.svg"), atomically: true, encoding: .utf8)

        let pdfBounds = CGRect(x: 0, y: 0, width: 300, height: 400)
        let pdfRenderer = UIGraphicsPDFRenderer(bounds: pdfBounds)
        let pdfData = pdfRenderer.pdfData { ctx in
            for pageNumber in 1...2 {
                ctx.beginPage()
                let title = "VibeArbor Sample PDF — Page \(pageNumber)" as NSString
                title.draw(
                    at: CGPoint(x: 24, y: 36),
                    withAttributes: [
                        .font: UIFont.systemFont(ofSize: 16, weight: .semibold),
                        .foregroundColor: UIColor.label,
                    ]
                )
            }
        }
        try pdfData.write(to: assetsDir.appendingPathComponent("sample.pdf"), options: .atomic)

        let binaryData = Data([0xFF, 0xFE, 0x00, 0x01, 0x80, 0x99])
        try binaryData.write(to: assetsDir.appendingPathComponent("sample.bin"), options: .atomic)

        // Minimal valid PCM WAV file (0.5 s silence, 8 kHz, mono, 16-bit LE)
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount: UInt32 = sampleRate / 2
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let pcmDataSize: UInt32 = sampleCount * UInt32(blockAlign)
        var wavData = Data(capacity: 44 + Int(pcmDataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wavData.append(contentsOf: $0) }
        }
        wavData.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) + pcmDataSize)
        wavData.append(contentsOf: "WAVE".utf8)
        wavData.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        wavData.append(contentsOf: "data".utf8)
        appendLE(pcmDataSize)
        wavData.append(Data(count: Int(pcmDataSize)))
        try wavData.write(to: assetsDir.appendingPathComponent("sample.wav"), options: .atomic)
    }
}

/// Deterministic offline `HTTPTransport` for `--ui-testing-mock-llm`.
final class MockUITestHTTPTransport: HTTPTransport, Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://openrouter.ai/api/v1")!
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = url.path.lowercased()

        if method == "GET" && path.hasSuffix("/models") {
            let payload = """
            {
              "data": [
                {
                  "id": "z-ai/glm-5.3-20260816:free",
                  "name": "GLM 5.3 Free (Mock UI Test)",
                  "context_length": 131072,
                  "top_provider": { "max_completion_tokens": 8192 },
                  "supported_parameters": ["tools", "reasoning"],
                  "pricing": { "prompt": "0", "completion": "0" }
                },
                {
                  "id": "openai/gpt-4o-mini",
                  "name": "GPT-4o Mini (Mock UI Test)",
                  "context_length": 128000,
                  "pricing": { "prompt": "0.00000015", "completion": "0.0000006" }
                }
              ]
            }
            """
            return makeResponse(url: url, statusCode: 200, contentType: "application/json", body: payload)
        }

        if method == "POST" && path.hasSuffix("/chat/completions") {
            let inspection = inspectChatRequest(request.httpBody)
            if inspection.latestUserText.contains("UITEST_EDIT_FILE") && !inspection.hasToolMessage {
                let toolArgs = #"{"path":"omp-created.txt","content":"Created by Mock OMP\n"}"#
                let chunk1 = makeSSELine([
                    "id": "chatcmpl-uitest-1",
                    "object": "chat.completion.chunk",
                    "choices": [[
                        "index": 0,
                        "delta": [
                            "role": "assistant",
                            "tool_calls": [[
                                "index": 0,
                                "id": "call_uitest_write_1",
                                "type": "function",
                                "function": [
                                    "name": "write",
                                    "arguments": toolArgs,
                                ],
                            ]],
                        ],
                        "finish_reason": NSNull(),
                    ]],
                ])
                let chunk2 = makeSSELine([
                    "id": "chatcmpl-uitest-1",
                    "object": "chat.completion.chunk",
                    "choices": [[
                        "index": 0,
                        "delta": [:] as [String: Any],
                        "finish_reason": "tool_calls",
                    ]],
                    "usage": [
                        "prompt_tokens": 120,
                        "completion_tokens": 24,
                    ],
                ])
                let sse = "\(chunk1)\n\(chunk2)\ndata: [DONE]\n\n"
                return makeResponse(url: url, statusCode: 200, contentType: "text/event-stream", body: sse)
            }

            let replyText = inspection.hasToolMessage ? "UITEST_MOCK_TOOL_DONE" : "UITEST_MOCK_REPLY_OK"
            let chunk1 = makeSSELine([
                "id": "chatcmpl-uitest-2",
                "object": "chat.completion.chunk",
                "choices": [[
                    "index": 0,
                    "delta": [
                        "role": "assistant",
                        "content": replyText,
                    ],
                    "finish_reason": NSNull(),
                ]],
            ])
            let chunk2 = makeSSELine([
                "id": "chatcmpl-uitest-2",
                "object": "chat.completion.chunk",
                "choices": [[
                    "index": 0,
                    "delta": [:] as [String: Any],
                    "finish_reason": "stop",
                ]],
                "usage": [
                    "prompt_tokens": 140,
                    "completion_tokens": 12,
                ],
            ])
            let sse = "\(chunk1)\n\(chunk2)\ndata: [DONE]\n\n"
            return makeResponse(url: url, statusCode: 200, contentType: "text/event-stream", body: sse)
        }

        return makeResponse(url: url, statusCode: 404, contentType: "application/json", body: #"{"error":"Not found in mock"}"#)
    }

    private func inspectChatRequest(_ bodyData: Data?) -> (latestUserText: String, hasToolMessage: Bool) {
        guard let bodyData,
              let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
              let messages = json["messages"] as? [[String: Any]]
        else {
            return ("", false)
        }

        var hasToolMessage = false
        var latestUserText = ""
        for msg in messages {
            let role = (msg["role"] as? String ?? "").lowercased()
            if role == "tool" {
                hasToolMessage = true
            } else if role == "user" {
                latestUserText = extractMessageText(msg["content"])
            }
        }
        return (latestUserText, hasToolMessage)
    }

    private func extractMessageText(_ rawContent: Any?) -> String {
        if let text = rawContent as? String {
            return text
        }
        if let parts = rawContent as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private func makeSSELine(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let jsonString = String(data: data, encoding: .utf8)
        else {
            return "data: {}\n"
        }
        return "data: \(jsonString)\n"
    }

    private func makeResponse(url: URL, statusCode: Int, contentType: String, body: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
        return (Data(body.utf8), response)
    }
}

/// Deterministic offline `HTTPTransport` for `--ui-testing-mock-copilot`.
final class MockInlineAIHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _completionRequestCount: Int = 0

    var completionRequestCount: Int {
        lock.withLock { _completionRequestCount }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://api.openai.com/v1")!
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = url.path.lowercased()

        if method == "GET" && path.hasSuffix("/models") {
            let body = #"{"data":[{"id":"gpt-4o-mini","name":"GPT-4o Mini (Mock Inline AI)"}]}"#
            return makeResponse(url: url, statusCode: 200, contentType: "application/json", body: body)
        }

        if method == "POST" && path.hasSuffix("/chat/completions") {
            lock.withLock {
                _completionRequestCount += 1
            }
            let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"console.log('inline ai ready');\"}}]}\n\ndata: [DONE]\n\n"
            return makeResponse(url: url, statusCode: 200, contentType: "text/event-stream", body: sse)
        }

        return makeResponse(url: url, statusCode: 404, contentType: "application/json", body: #"{"error":"Not found in mock inline AI transport"}"#)
    }

    private func makeResponse(url: URL, statusCode: Int, contentType: String, body: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
        return (Data(body.utf8), response)
    }
}
#endif
