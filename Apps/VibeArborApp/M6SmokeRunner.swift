#if DEBUG && os(iOS)
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M6SmokeRunner` for automated `--auto-m6-smoke` verification.
@MainActor
struct M6SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let acpOrchestrator: ACPOrchestrator
    let ompHost: OmpWebKitHost
    let executeExternalCommand: @MainActor (_ argv: [String], _ cwd: String) async -> (exitCode: Int32, stdout: String, stderr: String)
    let setSelectedSection: @MainActor (RootIDEView.SectionDestination) -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M6 Simulator smoke verification suite (`--auto-m6-smoke`).
enum M6SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m6-smoke")

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    private struct MockOmpSmokeHTTPTransport: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url ?? URL(string: "https://api.openai.com/v1/chat/completions")!
            let sse = """
            data: {"id":"m6-smoke","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"M6_SMOKE_AGENT_OK"},"finish_reason":null}]}

            data: {"id":"m6-smoke","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

            data: [DONE]

            """
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (Data(sse.utf8), response)
        }
    }

    @MainActor
    static func runIfRequested(context: M6SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m6-smoke") else {
            return
        }

        logger.notice("Starting --auto-m6-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()
            let worktreeRoot = layout.repos.path

            try verifyOmpRuntimeBundleResources()
            try await verifyOmpHostReady(ompHost: context.ompHost)
            try await verifyBuiltInWasmAndTUISmoke(ompHost: context.ompHost)
            try await verifyMockedAgentTurnAndStatePreservation(
                context: context,
                worktreeRoot: worktreeRoot
            )
            try await verifyOmpCLICommands(context: context, worktreeRoot: worktreeRoot)

            // Check 6: Render live oh-my-pi TUI in SwiftTerm inside Agent pane.
            context.setSelectedSection(.agent)
            context.acpOrchestrator.mode = .terminalTUI

            var tuiRunning = false
            for _ in 0..<30 {
                if let status = await context.ompHost.refreshStatus(), status.tuiRunning {
                    tuiRunning = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard tuiRunning else {
                throw SmokeError.failed("Agent Terminal TUI did not reach tuiRunning=true within 3s")
            }

            await context.ompHost.sendTUIInput("hello")
            var draftMatched = false
            var lastDraft = ""
            for _ in 0..<15 {
                let draft = await context.ompHost.tuiDraftText()
                lastDraft = draft
                if draft == "hello" {
                    draftMatched = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            await context.ompHost.sendTUIInput("\u{7F}\u{7F}\u{7F}\u{7F}\u{7F}")
            guard draftMatched else {
                throw SmokeError.failed("Agent Terminal TUI did not receive keystroke input (expected 'hello', got '\(lastDraft)')")
            }

            context.setActiveSmokeStatus("M6_SMOKE_ALL_PASS")
            logger.notice("Check 6/6 OK: Agent Terminal TUI mounted (tuiRunning=true) and live keystroke input verified")
            logger.notice("M6_SMOKE_ALL_PASS")
        } catch {
            let message = "M6_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: - 1. OmpRuntime Bundle Resource Verification

    private static func verifyOmpRuntimeBundleResources() throws {
        let requiredFiles: [(name: String, ext: String)] = [
            ("index", "html"),
            ("omp-ios.bundle", "js"),
            ("pi_natives.wasm32-wasip1", "wasm"),
        ]

        for file in requiredFiles {
            let fileName = "\(file.name).\(file.ext)"
            let locatedURL = Bundle.main.url(
                forResource: file.name,
                withExtension: file.ext,
                subdirectory: "OmpRuntime"
            ) ?? Bundle.main.resourceURL?
                .appendingPathComponent("OmpRuntime", isDirectory: true)
                .appendingPathComponent(fileName, isDirectory: false)

            guard let url = locatedURL,
                  FileManager.default.fileExists(atPath: url.path)
            else {
                throw SmokeError.failed("OmpRuntime/\(fileName) missing from Bundle.main")
            }

            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                throw SmokeError.failed("OmpRuntime/\(fileName) is empty (0 bytes)")
            }
        }

        logger.notice("Check 1/6 OK: Bundle.main/OmpRuntime resources verified")
    }

    // MARK: - 2. OmpWebKitHost Readiness & Version

    @MainActor
    private static func verifyOmpHostReady(ompHost: OmpWebKitHost) async throws {
        let ready = await ompHost.waitUntilReady(timeoutSeconds: 20)
        guard ready else {
            let detail = ompHost.lastError ?? "unknown error"
            throw SmokeError.failed("ompHost.waitUntilReady(20) returned false: \(detail)")
        }

        let status: OmpRuntimeStatus?
        if let cached = ompHost.runtimeStatus {
            status = cached
        } else {
            status = await ompHost.refreshStatus()
        }

        guard let status,
              status.ompVersion == "19.8.15",
              status.wasmLoaded
        else {
            throw SmokeError.failed(
                "Unexpected OmpRuntimeStatus: ompVersion=\(status?.ompVersion ?? "nil") wasmLoaded=\(String(describing: status?.wasmLoaded))"
            )
        }

        logger.notice("Check 2/6 OK: OmpWebKitHost ready (19.8.15, wasmLoaded=true)")
    }

    // MARK: - 3. Built-in Wasm & OmpTUISurface Smoke Check

    @MainActor
    private static func verifyBuiltInWasmAndTUISmoke(ompHost: OmpWebKitHost) async throws {
        let smoke = try await ompHost.runBuiltInSmokeCheck()
        guard smoke.wasmLoaded,
              smoke.wasmTarget == "wasm32-wasip1",
              smoke.visibleWidth > 0,
              smoke.highlightHasANSI,
              smoke.diffCount > 0,
              smoke.tuiHasANSI,
              smoke.tuiContainsBrand
        else {
            throw SmokeError.failed(
                "runBuiltInSmokeCheck failed: wasmLoaded=\(smoke.wasmLoaded) wasmTarget=\(smoke.wasmTarget) visibleWidth=\(smoke.visibleWidth) highlightHasANSI=\(smoke.highlightHasANSI) diffCount=\(smoke.diffCount) tuiHasANSI=\(smoke.tuiHasANSI) tuiContainsBrand=\(smoke.tuiContainsBrand)"
            )
        }

        logger.notice("Check 3/6 OK: pi_natives.wasm32-wasip1 & OmpTUISurface verified")
    }

    // MARK: - 4. Mocked Agent Turn & Sidebar Switch State Preservation

    @MainActor
    private static func verifyMockedAgentTurnAndStatePreservation(
        context: M6SmokeContext,
        worktreeRoot: String
    ) async throws {
        let ompHost = context.ompHost
        let orchestrator = context.acpOrchestrator

        let originalClient = ompHost.llmClient
        let originalResolver = ompHost.providerResolver
        let originalHostConsentChecker = ompHost.cloudConsentChecker
        let originalOrchestratorConsentChecker = orchestrator.cloudConsentChecker
        defer {
            ompHost.llmClient = originalClient
            ompHost.providerResolver = originalResolver
            ompHost.cloudConsentChecker = originalHostConsentChecker
            orchestrator.cloudConsentChecker = originalOrchestratorConsentChecker
        }

        let mockProvider = LLMProviderConfig(
            kind: .openAI,
            displayName: "M6 Smoke OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "app.vibearbor.smoke.m6"
        )
        ompHost.llmClient = UnifiedLLMClient(transport: MockOmpSmokeHTTPTransport())
        ompHost.providerResolver = { _ in (mockProvider, "sk-m6-smoke") }
        ompHost.cloudConsentChecker = { _ in true }
        orchestrator.cloudConsentChecker = { _ in true }

        orchestrator.mode = .terminalTUI
        orchestrator.clearConversation()
        await ompHost.clear()

        orchestrator.sendPrompt(
            "Respond with M6_SMOKE_AGENT_OK",
            provider: mockProvider,
            apiKey: "sk-m6-smoke",
            worktreeRoot: worktreeRoot
        )

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let done = orchestrator.state != .running && orchestrator.state != .waitingPermission
            let hasResponse = orchestrator.messages.contains {
                $0.role == .assistant && $0.content.contains("M6_SMOKE_AGENT_OK") && !$0.isStreaming
            }
            if done && hasResponse {
                break
            }
            if orchestrator.state == .failed {
                throw SmokeError.failed("Mocked Agent turn failed: \(orchestrator.lastErrorMessage ?? "unknown")")
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        let hasResponse = orchestrator.messages.contains {
            $0.role == .assistant && $0.content.contains("M6_SMOKE_AGENT_OK")
        }
        guard !orchestrator.messages.isEmpty, hasResponse else {
            throw SmokeError.failed(
                "Mocked Agent turn did not populate orchestrator.messages (count=\(orchestrator.messages.count), state=\(orchestrator.state.rawValue))"
            )
        }

        let countBeforeSwitch = orchestrator.messages.count
        context.setSelectedSection(.changes)
        try? await Task.sleep(for: .milliseconds(150))
        context.setSelectedSection(.agent)
        try? await Task.sleep(for: .milliseconds(150))

        guard orchestrator.messages.count == countBeforeSwitch,
              !orchestrator.messages.isEmpty
        else {
            throw SmokeError.failed(
                "Agent messages were lost across sidebar switch (before=\(countBeforeSwitch), after=\(orchestrator.messages.count))"
            )
        }

        orchestrator.clearConversation()
        await ompHost.clear()

        logger.notice("Check 4/6 OK: Mocked Agent turn & sidebar state preservation verified")
    }

    // MARK: - 5. omp CLI Commands (version & status)

    @MainActor
    private static func verifyOmpCLICommands(
        context: M6SmokeContext,
        worktreeRoot: String
    ) async throws {
        let versionResult = await context.executeExternalCommand(["omp", "version"], worktreeRoot)
        guard versionResult.exitCode == 0,
              versionResult.stdout.contains("oh-my-pi 19.8.15")
        else {
            throw SmokeError.failed(
                "omp version failed (exit=\(versionResult.exitCode)): stdout='\(versionResult.stdout)' stderr='\(versionResult.stderr)'"
            )
        }

        let statusResult = await context.executeExternalCommand(["omp", "status"], worktreeRoot)
        guard statusResult.exitCode == 0,
              statusResult.stdout.contains("19.8.15"),
              statusResult.stdout.contains("ready=true")
        else {
            throw SmokeError.failed(
                "omp status failed (exit=\(statusResult.exitCode)): stdout='\(statusResult.stdout)' stderr='\(statusResult.stderr)'"
            )
        }

        logger.notice("Check 5/6 OK: omp version & omp status verified")
    }
}
#endif
