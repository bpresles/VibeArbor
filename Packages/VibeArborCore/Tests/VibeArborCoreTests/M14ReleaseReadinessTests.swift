import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

private final class M14CanaryCatalogTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var capturedHeaders: [[String: String]] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let headers = request.allHTTPHeaderFields ?? [:]
        lock.withLock {
            capturedHeaders.append(headers)
        }
        let body = Data(#"{"data":[{"id":"gpt-5","name":"GPT-5"},{"id":"o3","name":"o3"}]}"#.utf8)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.openai.com/v1/models")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (body, response)
    }

    func recordedHeaders() -> [[String: String]] {
        lock.withLock { capturedHeaders }
    }
}

@Suite("M14 Release Readiness & Secret-Free Persistence Audit", .serialized)
struct M14ReleaseReadinessTests {
    @Test("All 5 persisted/exported disk files remain 100% free of canary secrets")
    func secretFreeDiskPersistenceAcrossAllStoresAndDiagnostics() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m14-audit-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("db", isDirectory: true)
        let ompRoot = tempRoot.appendingPathComponent("omp", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ompRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let llmCanary = "sk-m14-canary-llm-secret-999"
        let searchCanary = "tvly-m14-canary-search-secret-999"
        let mcpCanary = "mcp-m14-canary-bearer-999"
        let urlUserCanary = "user-canary"
        let urlPassCanary = "pass-canary"
        let urlQueryCanary = "query-canary-999"

        let allCanaries = [
            llmCanary,
            searchCanary,
            mcpCanary,
            urlUserCanary,
            urlPassCanary,
            urlQueryCanary,
        ]

        let keychain = InMemoryKeychainStore()

        // 1. LLMProviderStore -> llm-providers.json
        let llmFileURL = dbDir.appendingPathComponent("llm-providers.json", isDirectory: false)
        let llmStore = LLMProviderStore(keychain: keychain, metadataFileURL: llmFileURL)
        let savedLLM = try llmStore.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "M14 Canary OpenAI",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-5",
                isLANEndpoint: false,
                keychainTag: ""
            ),
            apiKey: llmCanary
        )
        #expect(try llmStore.loadAPIKey(for: savedLLM) == llmCanary)
        #expect(FileManager.default.fileExists(atPath: llmFileURL.path))

        // 2. WebSearchConfigStore -> web-search-providers.json
        let webSearchFileURL = dbDir.appendingPathComponent("web-search-providers.json", isDirectory: false)
        let webSearchStore = WebSearchConfigStore(keychain: keychain, metadataFileURL: webSearchFileURL)
        _ = try webSearchStore.saveAPIKey(searchCanary, for: .tavily)
        #expect(try webSearchStore.loadAPIKey(for: .tavily) == searchCanary)
        #expect(FileManager.default.fileExists(atPath: webSearchFileURL.path))

        // 3. ProviderModelCatalogService -> provider-model-catalogs.json
        let catalogFileURL = dbDir.appendingPathComponent("provider-model-catalogs.json", isDirectory: false)
        let catalogTransport = M14CanaryCatalogTransport()
        let catalogService = ProviderModelCatalogService(
            transport: catalogTransport,
            cacheFileURL: catalogFileURL
        )
        let refreshedCatalog = try await catalogService.refreshModels(for: savedLLM, apiKey: llmCanary)
        #expect(refreshedCatalog.models.map(\.id) == ["gpt-5", "o3"])
        #expect(catalogTransport.recordedHeaders().first?["Authorization"] == "Bearer \(llmCanary)")
        let reloadedCatalogService = ProviderModelCatalogService(cacheFileURL: catalogFileURL)
        #expect(reloadedCatalogService.cachedCatalog(for: savedLLM.id) == refreshedCatalog)
        #expect(FileManager.default.fileExists(atPath: catalogFileURL.path))

        // 4. MCPServerStore -> mcp-servers.json + <ompRoot>/agent/mcp.json
        let mcpMetadataURL = dbDir.appendingPathComponent("mcp-servers.json", isDirectory: false)
        let mcpStore = MCPServerStore(
            keychain: keychain,
            metadataFileURL: mcpMetadataURL,
            ompConfigRoot: ompRoot
        )
        let savedMCP = try mcpStore.saveServer(
            MCPServerRecord(
                name: "canary-mcp",
                transport: "http",
                url: "https://mcp.example.com/v1",
                enabled: true,
                isLANEndpoint: false,
                allowPlaintextLAN: false,
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer \(mcpCanary)"
        )
        #expect(mcpStore.hasStoredSecret(for: savedMCP))
        #expect(FileManager.default.fileExists(atPath: mcpMetadataURL.path))
        #expect(FileManager.default.fileExists(atPath: mcpStore.mirrorFileURL.path))

        // 5. RuntimeMaintenanceService diagnostics export -> diagnostics-report.json
        let auditLog = NetworkAuditLog()
        auditLog.record(
            tool: "web_fetch",
            method: "GET",
            url: "https://\(urlUserCanary):\(urlPassCanary)@api.example.com/v1?api_key=\(urlQueryCanary)",
            decision: .approved,
            httpStatus: 200
        )
        let maintenance = RuntimeMaintenanceService()
        let report = await maintenance.buildAnonymizedDiagnosticsReport(
            networkAuditLog: auditLog,
            appVersion: "1.0",
            osVersion: "iPadOS 26.0"
        )
        let diagnosticsData = try maintenance.encodeDiagnosticsJSON(report)
        let diagnosticsFileURL = dbDir.appendingPathComponent("diagnostics-report.json", isDirectory: false)
        try diagnosticsData.write(to: diagnosticsFileURL, options: .atomic)
        #expect(FileManager.default.fileExists(atPath: diagnosticsFileURL.path))
        #expect(report.recentNetworkAuditHosts.contains("api.example.com"))

        // Assert every generated disk artifact exists and contains zero canary secrets.
        let filesToAudit: [(label: String, url: URL)] = [
            ("llm-providers.json", llmFileURL),
            ("web-search-providers.json", webSearchFileURL),
            ("provider-model-catalogs.json", catalogFileURL),
            ("mcp-servers.json", mcpMetadataURL),
            ("mcp.json", mcpStore.mirrorFileURL),
            ("diagnostics-report.json", diagnosticsFileURL),
        ]

        for (label, url) in filesToAudit {
            #expect(FileManager.default.fileExists(atPath: url.path), "Missing \(label)")
            let contents = try String(contentsOf: url, encoding: .utf8)
            #expect(!contents.isEmpty, "Empty \(label)")
            for canary in allCanaries {
                #expect(
                    !contents.contains(canary),
                    "Canary secret '\(canary)' leaked into persisted/exported file \(label)"
                )
            }
        }
    }

    @Test("VibeArborProductID defines monthly/yearly/lifetime and resolver separates promo lifetime from subscriptions")
    func productIdentifiersAndLifetimeSeparation() async {
        #expect(VibeArborProductID.monthly.rawValue == "app.vibearbor.pro.monthly")
        #expect(VibeArborProductID.yearly.rawValue == "app.vibearbor.pro.yearly")
        #expect(VibeArborProductID.lifetime.rawValue == "app.vibearbor.pro.lifetime")
        #expect(Set(VibeArborProductID.allCases) == Set([.monthly, .yearly, .lifetime]))
        #expect(VibeArborProductID.allCases.count == 3)

        // Annual savings calculation matches fallback 17% (9.99 €/mo vs 99.99 €/yr)
        #expect(
            EntitlementProductSummary.annualSavingsPercent(
                monthlyPrice: Decimal(string: "9.99")!,
                yearlyPrice: Decimal(string: "99.99")!
            ) == 17
        )

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let past = now.addingTimeInterval(-3600)

        // Expired monthly/yearly subscriptions transition cleanly to Read & Export Only
        for subID in [VibeArborProductID.monthly, VibeArborProductID.yearly] {
            let expiredStatus = EntitlementResolver.resolve(
                snapshots: [
                    EntitlementTransactionSnapshot(
                        productID: subID.rawValue,
                        isRevoked: false,
                        isVerified: true,
                        isIntroductoryFreeTrial: false,
                        expirationDate: past,
                        willAutoRenew: false
                    )
                ],
                now: now
            )
            #expect(expiredStatus == .readAndExportOnly(reason: .subscriptionExpired))
        }

        // Lifetime is a non-subscription promo-code unlock and never expires
        let lifetimeStatus = EntitlementResolver.resolve(
            snapshots: [
                EntitlementTransactionSnapshot(
                    productID: VibeArborProductID.lifetime.rawValue,
                    isRevoked: false,
                    isVerified: true,
                    isIntroductoryFreeTrial: false,
                    expirationDate: past,
                    willAutoRenew: false
                )
            ],
            now: now
        )
        #expect(lifetimeStatus == .lifetimeUnlocked)
        #expect(lifetimeStatus.canMutate)
        #expect(lifetimeStatus.canExecute)
        #expect(!lifetimeStatus.isReadOnly)

        // Default unentitled EntitlementGate starts in Read & Export Only
        let defaultGate = await MainActor.run { EntitlementGate() }
        let isReadOnly = await MainActor.run { defaultGate.isReadOnly }
        let canMutate = await MainActor.run { defaultGate.canMutate }
        let canExecute = await MainActor.run { defaultGate.canExecute }
        #expect(isReadOnly)
        #expect(!canMutate)
        #expect(!canExecute)
    }
}
