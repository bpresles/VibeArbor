import Foundation
import Network
import Testing
@testable import VibeArborCore

@Suite("OmpStatsServer & OmpStatsStore", .serialized)
struct OmpStatsServerTests {
    // MARK: - Fixtures

    private static func makeTempSessionsDir() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("omp-stats-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private static func iso(_ date: Date) -> String {
        date.ISO8601Format(.iso8601)
    }

    private static func writeJSONL(_ lines: [String], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let content = lines.joined(separator: "\n") + "\n"
        try Data(content.utf8).write(to: url)
    }

    private static func populateRichFixture(in sessionsDir: URL, now: Date) throws -> (
        mainSessionURL: URL,
        subagentURL: URL,
        advisorURL: URL,
        outsideFileURL: URL
    ) {
        let projectDir = sessionsDir.appendingPathComponent("--Users--dev--myapp--", isDirectory: true)
        let sessionStem = "2026-12-29T10-00-00-000Z_abc123"
        let mainURL = projectDir.appendingPathComponent("\(sessionStem).jsonl")
        let artifactsDir = projectDir.appendingPathComponent(sessionStem, isDirectory: true)
        let subagentURL = artifactsDir.appendingPathComponent("Scout1.jsonl")
        let advisorURL = artifactsDir.appendingPathComponent("__advisor.jsonl")

        let outsideURL = sessionsDir.deletingLastPathComponent().appendingPathComponent("secret-\(UUID().uuidString).jsonl")
        try writeJSONL(["{\"type\":\"session\",\"id\":\"secret\"}"], to: outsideURL)

        let t0 = now.addingTimeInterval(-600)
        let t1 = now.addingTimeInterval(-590)
        let t2 = now.addingTimeInterval(-580)
        let t3 = now.addingTimeInterval(-570)
        let t4 = now.addingTimeInterval(-560)
        let t5 = now.addingTimeInterval(-550)
        let t6 = now.addingTimeInterval(-540)
        let t7 = now.addingTimeInterval(-530)

        let t1Ms = Int64(t1.timeIntervalSince1970 * 1000)
        let t2Ms = Int64(t2.timeIntervalSince1970 * 1000)
        let t3Ms = Int64(t3.timeIntervalSince1970 * 1000)
        let t5Ms = Int64(t5.timeIntervalSince1970 * 1000)
        let t6Ms = Int64(t6.timeIntervalSince1970 * 1000)

        let mainLines: [String] = [
            "{\"type\":\"session\",\"id\":\"sess-1\",\"cwd\":\"/Users/dev/myapp\",\"title\":\"Build stats server\",\"timestamp\":\"\(iso(t0))\"}",
            "{\"type\":\"message\",\"id\":\"u1\",\"parentId\":null,\"timestamp\":\"\(iso(t0))\",\"message\":{\"role\":\"user\",\"content\":\"WHAT THE HELL, you broke it again! wtf\"}}",
            "{\"type\":\"message\",\"id\":\"a1\",\"parentId\":\"u1\",\"timestamp\":\"\(iso(t1))\",\"message\":{\"role\":\"assistant\",\"model\":\"claude-sonnet-4\",\"provider\":\"anthropic\",\"api\":\"anthropic-messages\",\"timestamp\":\(t1Ms),\"duration\":2000,\"ttft\":350,\"stopReason\":\"toolUse\",\"usage\":{\"input\":1000,\"output\":200,\"cacheRead\":4000,\"cacheWrite\":500,\"totalTokens\":5700,\"premiumRequests\":1,\"cost\":{\"input\":0.003,\"output\":0.003,\"cacheRead\":0.0012,\"cacheWrite\":0.0018,\"total\":0.009}},\"content\":[{\"type\":\"toolCall\",\"id\":\"tc-read\",\"name\":\"read\",\"arguments\":{\"path\":\"README.md\"}},{\"type\":\"toolCall\",\"id\":\"tc-bash\",\"name\":\"bash\",\"arguments\":{\"command\":\"swift test\"}}]}}",
            "{\"type\":\"message\",\"id\":\"tr1\",\"parentId\":\"a1\",\"timestamp\":\"\(iso(t2))\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"tc-read\",\"toolName\":\"read\",\"isError\":false,\"timestamp\":\(t2Ms),\"content\":[{\"type\":\"text\",\"text\":\"Hello world\"}]}}",
            "{\"type\":\"message\",\"id\":\"tr2\",\"parentId\":\"tr1\",\"timestamp\":\"\(iso(t2))\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"tc-bash\",\"toolName\":\"bash\",\"isError\":true,\"timestamp\":\(t2Ms),\"content\":[{\"type\":\"text\",\"text\":\"Test failed\"}]}}",
            "{\"type\":\"message\",\"id\":\"u2\",\"parentId\":\"tr2\",\"timestamp\":\"\(iso(t3))\",\"message\":{\"role\":\"user\",\"content\":\"No, wait - still broken\"}}",
            "{\"type\":\"message\",\"id\":\"a2\",\"parentId\":\"u2\",\"timestamp\":\"\(iso(t3))\",\"message\":{\"role\":\"assistant\",\"model\":\"gpt-5\",\"provider\":\"openai\",\"api\":\"openai-responses\",\"timestamp\":\(t3Ms),\"stopReason\":\"error\",\"errorMessage\":\"Rate limit exceeded\",\"usage\":{\"input\":500,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":500,\"durationMs\":1500,\"ttftMs\":400,\"cost\":{\"input\":0.001,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.001}},\"content\":[]}}",
            "{\"type\":\"model_usage\",\"id\":\"mu1\",\"parentId\":\"a2\",\"timestamp\":\"\(iso(t4))\",\"purpose\":\"title\",\"api\":\"anthropic-messages\",\"provider\":\"anthropic\",\"model\":\"claude-haiku-4\",\"usage\":{\"input\":100,\"output\":20,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":120,\"durationMs\":300,\"ttftMs\":100,\"cost\":{\"input\":0.0001,\"output\":0.0001,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.0002}}}",
            "{\"type\":\"model_usage\",\"id\":\"mu2\",\"parentId\":\"mu1\",\"timestamp\":\"\(iso(t4))\",\"purpose\":\"judge\",\"api\":\"typesafe\",\"provider\":\"stencil\",\"model\":\"jev-latest\",\"usage\":{\"input\":50,\"output\":5,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":55,\"cost\":{\"input\":0.00005,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.00005}}}",
            "{\"type\":\"compaction\",\"id\":\"c1\",\"parentId\":\"mu2\",\"timestamp\":\"\(iso(t5))\",\"method\":\"snapcompact\",\"tokensBefore\":20000,\"tokensAfter\":5000}",
            "{\"type\":\"model_change\",\"id\":\"mc1\",\"parentId\":\"c1\",\"timestamp\":\"\(iso(t5))\",\"model\":\"claude-sonnet-4\"}"
        ]
        try writeJSONL(mainLines, to: mainURL)

        let subLines: [String] = [
            "{\"type\":\"session\",\"id\":\"sub-1\",\"timestamp\":\"\(iso(t5))\"}",
            "{\"type\":\"session_init\",\"id\":\"si-1\",\"parentId\":null,\"timestamp\":\"\(iso(t5))\",\"agent\":\"scout\",\"resolvedModel\":\"claude-haiku-4\"}",
            "{\"type\":\"message\",\"id\":\"sub-a1\",\"parentId\":\"si-1\",\"timestamp\":\"\(iso(t5))\",\"message\":{\"role\":\"assistant\",\"model\":\"claude-haiku-4\",\"provider\":\"anthropic\",\"api\":\"anthropic-messages\",\"timestamp\":\(t5Ms),\"duration\":800,\"ttft\":120,\"stopReason\":\"stop\",\"usage\":{\"input\":300,\"output\":100,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":400,\"cost\":{\"input\":0.0003,\"output\":0.0005,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.0008}},\"content\":[{\"type\":\"text\",\"text\":\"Scout done\"}]}}"
        ]
        try writeJSONL(subLines, to: subagentURL)

        let advLines: [String] = [
            "{\"type\":\"session\",\"id\":\"adv-1\",\"timestamp\":\"\(iso(t6))\"}",
            "{\"type\":\"message\",\"id\":\"adv-a1\",\"parentId\":null,\"timestamp\":\"\(iso(t6))\",\"message\":{\"role\":\"assistant\",\"model\":\"claude-opus-4\",\"provider\":\"anthropic\",\"api\":\"anthropic-messages\",\"timestamp\":\(t6Ms),\"duration\":1000,\"ttft\":200,\"stopReason\":\"stop\",\"usage\":{\"input\":200,\"output\":50,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":250,\"cost\":{\"input\":0.001,\"output\":0.001,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.002}},\"content\":[{\"type\":\"text\",\"text\":\"Advice\"}]}}"
        ]
        try writeJSONL(advLines, to: advisorURL)

        // Add a second project folder without cwd header to test `--foo--bar--` decoding
        let secondProjectURL = sessionsDir
            .appendingPathComponent("--foo--bar--", isDirectory: true)
            .appendingPathComponent("2026-12-29T11-00-00-000Z_def456.jsonl")
        let t7Ms = Int64(t7.timeIntervalSince1970 * 1000)
        try writeJSONL([
            "{\"type\":\"session\",\"id\":\"sess-2\",\"timestamp\":\"\(iso(t7))\"}",
            "{\"type\":\"message\",\"id\":\"s2-a1\",\"parentId\":null,\"timestamp\":\"\(iso(t7))\",\"message\":{\"role\":\"assistant\",\"model\":\"gpt-5\",\"provider\":\"openai\",\"api\":\"openai-responses\",\"timestamp\":\(t7Ms),\"duration\":500,\"stopReason\":\"stop\",\"usage\":{\"input\":100,\"output\":50,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":150,\"cost\":{\"input\":0.0005,\"output\":0.0005,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.001}},\"content\":[]}}"
        ], to: secondProjectURL)

        return (mainURL, subagentURL, advisorURL, outsideURL)
    }

    // MARK: - 1. Parsing & Aggregation Tests

    @Test("Parses main, subagent, advisor, tool calls, side channels, compaction gain, and frustration")
    func parsingAndAggregation() async throws {
        let sessionsDir = try Self.makeTempSessionsDir()
        defer { try? FileManager.default.removeItem(at: sessionsDir) }

        let now = Date()
        let fixture = try Self.populateRichFixture(in: sessionsDir, now: now)
        let store = OmpStatsStore(sessionsDirectory: sessionsDir, nowProvider: { now })
        let status = await store.sync()
        #expect(status.version == 1)
        #expect(status.sync.phase == "idle")

        let overview = await store.overviewStats(range: "24h")
        // 2 main + 2 model_usage + 1 subagent + 1 advisor + 1 second project = 7 message rows
        #expect(overview.overall.totalRequests == 7)
        #expect(overview.overall.failedRequests == 1)
        #expect(overview.overall.successfulRequests == 6)
        #expect(overview.overall.totalInputTokens == 2250)
        #expect(overview.overall.totalOutputTokens == 425)
        #expect(overview.overall.totalCacheReadTokens == 4000)
        #expect(overview.overall.totalCacheWriteTokens == 500)
        #expect(overview.overall.avgDuration != nil)
        #expect(overview.overall.avgTtft != nil)

        // Agent type attribution: main (3: 2 in main session + 1 in second project), subagent (1), advisor (1)
        let agentMap = Dictionary(uniqueKeysWithValues: overview.byAgentType.map { ($0.agentType, $0) })
        #expect(agentMap["main"]?.totalRequests == 3)
        #expect(agentMap["subagent"]?.totalRequests == 1)
        #expect(agentMap["advisor"]?.totalRequests == 1)

        // Side channels: title (decision: false) and judge (decision: true)
        #expect(overview.bySideChannel.count == 2)
        let titleSC = overview.bySideChannel.first(where: { $0.category == "title" })
        let judgeSC = overview.bySideChannel.first(where: { $0.category == "judge" })
        #expect(titleSC?.decision == false)
        #expect(judgeSC?.decision == true)

        // Tools: read (0 errors, 11 chars) & bash (1 error, 11 chars)
        let tools = await store.toolDashboardStats(range: "24h")
        #expect(tools.byTool.count == 2)
        let bash = tools.byTool.first(where: { $0.tool == "bash" })
        let read = tools.byTool.first(where: { $0.tool == "read" })
        #expect(bash?.calls == 1)
        #expect(bash?.errors == 1)
        #expect(bash?.resultChars == "Test failed".count)
        #expect(read?.calls == 1)
        #expect(read?.errors == 0)
        #expect(read?.resultChars == "Hello world".count)
        #expect(tools.byToolModel.count == 2)

        // Providers & 0..23 hourly burn
        let providers = await store.providerDashboardStats(range: "24h")
        #expect(providers.providers.count == 3) // anthropic, openai, stencil
        #expect(providers.hourly.count == 3 * 24)

        // Folders: /Users/dev/myapp (from cwd) and /foo/bar (decoded from --foo--bar--)
        let folders = await store.folderStats(range: "24h")
        let folderSet = Set(folders.map(\.folder))
        #expect(folderSet.contains("/Users/dev/myapp"))
        #expect(folderSet.contains("/foo/bar"))

        // Frustration: u1 (yelling + profanity + blame) and u2 (negation + repetition)
        let frustration = await store.frustrationDashboardStats(range: "24h")
        #expect(frustration.judgeAvailable == false)
        #expect(frustration.overall.messages == 2)
        #expect(frustration.overall.annoyed == 2)
        #expect(frustration.overall.atAssistant == 2)
        #expect(frustration.overall.angry == 1) // u1 has yelling + profanity + blame
        #expect(frustration.byModel.count == 2)

        // Gain: compaction 20000 -> 5000 = 15000 savedTokens
        let gain = await store.gainDashboardStats(range: "24h", project: nil)
        #expect(gain.overall.savedTokens == 15000)
        #expect(gain.overall.hits == 1)
        #expect(gain.bySource.compaction.savedTokens == 15000)
        #expect(gain.projects.contains("/Users/dev/myapp"))

        // Sessions list with limit & search query
        let allSessions = await store.sessionSummaries(limit: 100, query: nil)
        #expect(allSessions.count == 2)
        let mainSummary = allSessions.first(where: { $0.file == fixture.mainSessionURL.resolvingSymlinksInPath().standardizedFileURL.path })
        #expect(mainSummary?.subagents == 2) // Scout1 + __advisor
        #expect(mainSummary?.title == "Build stats server")

        let filtered = await store.sessionSummaries(limit: 1, query: "Build stats")
        #expect(filtered.count == 1)

        // Recent & Errors & RequestDetails
        let recent = await store.recentRequests(limit: 2)
        #expect(recent.count == 2)
        let errors = await store.recentErrors(range: "24h", limit: 10)
        #expect(errors.count == 1)
        #expect(errors[0].errorMessage == "Rate limit exceeded")
        #expect(errors[0].duration == 1500) // fallback from usage.durationMs
        #expect(errors[0].ttft == 400) // fallback from usage.ttftMs

        let detailsData = await store.requestDetailsJSON(id: errors[0].id)
        #expect(detailsData != nil)
        let detailsObj = try JSONSerialization.jsonObject(with: try #require(detailsData)) as? [String: Any]
        #expect((detailsObj?["messages"] as? [Any])?.count == 1)
        #expect(detailsObj?["output"] != nil)
    }

    // MARK: - 2. Live HTTP Server, Static Assets, All Endpoints, Security & SSE

    @Test("Serves static assets, all API payloads, Host guard, trace containment, ETag 304, SSE, and clean stop")
    func liveServerEndToEnd() async throws {
        let sessionsDir = try Self.makeTempSessionsDir()
        defer { try? FileManager.default.removeItem(at: sessionsDir) }

        let now = Date()
        let fixture = try Self.populateRichFixture(in: sessionsDir, now: now)

        // Create symlink inside sessionsDir that escapes to outsideFileURL
        let escapingSymlink = sessionsDir
            .appendingPathComponent("--Users--dev--myapp--", isDirectory: true)
            .appendingPathComponent("escape.jsonl")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: fixture.outsideFileURL)

        // Create child-transcript symlink inside <sessionStem>/escape.jsonl pointing outside sessionsDir
        let childEscapingSymlink = fixture.mainSessionURL
            .deletingPathExtension()
            .appendingPathComponent("child-escape.jsonl")
        try FileManager.default.createSymbolicLink(at: childEscapingSymlink, withDestinationURL: fixture.outsideFileURL)

        let store = OmpStatsStore(sessionsDirectory: sessionsDir, nowProvider: { now })
        let server = OmpStatsServer(store: store)
        defer { server.stop() }

        let dashboardURL = try await server.start(preferredPort: 0)
        let portInt = try #require(dashboardURL.port)
        let port = UInt16(portInt)
        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        #expect(dashboardURL.absoluteString == "http://127.0.0.1:\(port)/#/overview?range=24h")

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // Static assets from Bundle.module
        for (path, expectedMime, needle) in [
            ("/", "text/html", "<div id=\"root\">"),
            ("/index.js", "application/javascript", "function"),
            ("/index.css", "text/css", ":root"),
        ] {
            let (data, response) = try await session.data(from: baseURL.appendingPathComponent(path == "/" ? "" : path))
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.value(forHTTPHeaderField: "X-Omp-Stats-Dashboard") == "2")
            #expect(http.value(forHTTPHeaderField: "X-Omp-Stats-Hostname") == "127.0.0.1")
            let contentType = try #require(http.value(forHTTPHeaderField: "Content-Type"))
            #expect(contentType.contains(expectedMime))
            #expect(!data.isEmpty)
            let text = String(data: data, encoding: .utf8) ?? ""
            #expect(text.contains(needle))
        }

        // Verify favicon.ico served from Bundle.module
        let (favData, favResp) = try await session.data(from: baseURL.appendingPathComponent("favicon.ico"))
        let favHttp = try #require(favResp as? HTTPURLResponse)
        #expect(favHttp.statusCode == 200)
        #expect(favHttp.value(forHTTPHeaderField: "Content-Type")?.contains("image/x-icon") == true)
        #expect(!favData.isEmpty)

        // Verify ALL JSON dashboard endpoints return 200 and valid JSON shapes
        let jsonEndpoints = [
            "/api/status",
            "/api/stats?range=24h",
            "/api/stats/overview?range=24h",
            "/api/stats/model-dashboard?range=24h",
            "/api/stats/models?range=24h",
            "/api/stats/providers?range=24h",
            "/api/stats/provider-windows?range=24h",
            "/api/stats/costs?range=24h",
            "/api/stats/tools?range=24h",
            "/api/stats/folders?range=24h",
            "/api/stats/timeseries?range=24h",
            "/api/stats/recent?limit=10",
            "/api/stats/errors?range=24h&limit=10",
            "/api/stats/frustration?range=24h",
            "/api/frustration/estimate?range=24h",
            "/api/stats/gain?range=24h",
            "/api/stats/spotlight?range=24h&agent=all",
            "/api/sessions?limit=50",
            "/api/close",
        ]

        for endpoint in jsonEndpoints {
            let url = URL(string: "http://127.0.0.1:\(port)\(endpoint)")!
            let (data, response) = try await session.data(from: url)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200, "Failed endpoint \(endpoint)")
            _ = try JSONSerialization.jsonObject(with: data)
        }

        // Verify Spotlight payload contains all required nested keys and explicit null experimentStart
        let (spotData, _) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/api/stats/spotlight?range=24h&agent=all")!)
        let spot = try #require(try JSONSerialization.jsonObject(with: spotData) as? [String: Any])
        for requiredKey in [
            "sessions", "experimentStart", "gross", "clawback", "compounding",
            "series", "share", "recent", "sessionList", "holdouts", "scoreFree",
            "adjusted", "ranking", "steps", "timeCost", "coverage", "fetchBack",
            "economics", "gaps", "overhead",
        ] {
            #expect(spot.keys.contains(requiredKey), "Spotlight missing key \(requiredKey)")
        }
        #expect(spot["experimentStart"] is NSNull)

        // Verify /api/stats/spotlight/session returns 404
        let (_, spotSessionResp) = try await session.data(
            from: URL(string: "http://127.0.0.1:\(port)/api/stats/spotlight/session?file=foo.jsonl")!
        )
        #expect((spotSessionResp as? HTTPURLResponse)?.statusCode == 404)

        // Verify trace security: traversal & escaping symlink & non-.jsonl rejected with 400
        for badFile in ["../secret.jsonl", escapingSymlink.path, "not-a-trace.txt"] {
            var comps = URLComponents(string: "http://127.0.0.1:\(port)/api/session/trace")!
            comps.queryItems = [URLQueryItem(name: "file", value: badFile)]
            let (_, resp) = try await session.data(from: comps.url!)
            #expect((resp as? HTTPURLResponse)?.statusCode == 400, "Expected 400 for \(badFile)")
        }

        // Verify trace 200 + ETag + 304 Not Modified
        var traceComps = URLComponents(string: "http://127.0.0.1:\(port)/api/session/trace")!
        traceComps.queryItems = [URLQueryItem(name: "file", value: fixture.mainSessionURL.path)]
        let (traceData, traceResp) = try await session.data(from: traceComps.url!)
        let traceHttp = try #require(traceResp as? HTTPURLResponse)
        #expect(traceHttp.statusCode == 200)
        let etag = try #require(traceHttp.value(forHTTPHeaderField: "ETag"))
        let traceObj = try #require(try JSONSerialization.jsonObject(with: traceData) as? [String: Any])
        #expect((traceObj["tracks"] as? [Any])?.count == 3) // main + Scout1 + __advisor

        var revalReq = URLRequest(url: traceComps.url!, cachePolicy: .reloadIgnoringLocalCacheData)
        revalReq.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let (_, revalResp) = try await session.data(for: revalReq)
        #expect((revalResp as? HTTPURLResponse)?.statusCode == 304)

        // Verify /api/session/entry returns full entry
        var entryComps = URLComponents(string: "http://127.0.0.1:\(port)/api/session/entry")!
        entryComps.queryItems = [
            URLQueryItem(name: "file", value: fixture.mainSessionURL.path),
            URLQueryItem(name: "id", value: "a1"),
        ]
        let (entryData, entryResp) = try await session.data(from: entryComps.url!)
        #expect((entryResp as? HTTPURLResponse)?.statusCode == 200)
        let entryObj = try #require(try JSONSerialization.jsonObject(with: entryData) as? [String: Any])
        #expect((entryObj["entry"] as? [String: Any])?["id"] as? String == "a1")

        // Verify Host: evil.example.com returns 403 over raw TCP
        let rawStatus = try await sendRawHTTP(
            port: port,
            requestText: "GET /api/status HTTP/1.1\r\nHost: evil.example.com\r\nConnection: close\r\n\r\n"
        )
        #expect(rawStatus.starts(with: "HTTP/1.1 403"))

        // Verify GET /api/events streams immediate LiveStatus frame containing "version"
        let sseFrame = try await readFirstSSEFrame(port: port)
        #expect(sseFrame.contains("data: {"))
        #expect(sseFrame.contains("\"version\""))

        // Verify POST /api/sync returns 202 and POST /api/frustration/judge requires X-Omp-Stats-Action: 1
        var syncReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/sync")!)
        syncReq.httpMethod = "POST"
        let (_, syncResp) = try await session.data(for: syncReq)
        #expect((syncResp as? HTTPURLResponse)?.statusCode == 202)

        var judgeReqNoHeader = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/frustration/judge?range=24h")!)
        judgeReqNoHeader.httpMethod = "POST"
        let (_, judgeResp403) = try await session.data(for: judgeReqNoHeader)
        #expect((judgeResp403 as? HTTPURLResponse)?.statusCode == 403)

        var judgeReqWithHeader = judgeReqNoHeader
        judgeReqWithHeader.setValue("1", forHTTPHeaderField: "X-Omp-Stats-Action")
        let (_, judgeResp503) = try await session.data(for: judgeReqWithHeader)
        #expect((judgeResp503 as? HTTPURLResponse)?.statusCode == 503)

        // Verify EADDRINUSE fallback when preferredPort is already bound
        let fallbackServer = OmpStatsServer(store: store)
        defer { fallbackServer.stop() }
        let fallbackURL = try await fallbackServer.start(preferredPort: port)
        #expect(fallbackURL.port != portInt)

        // Verify clean stop
        server.stop()
        #expect(server.currentURL == nil)
    }

    // MARK: - 3. OmpVfsBridge Session vs Config Mutation Isolation

    @Test("OmpVfsBridge isolates onOmpSessionsMutated from onOmpConfigMutated")
    func vfsBridgeIsolatesSessionsAndConfigMutations() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("omp-vfs-isolation-\(UUID().uuidString)", isDirectory: true)
        let ompRoot = tempRoot.appendingPathComponent("omp", isDirectory: true)
        let worktreeRoot = tempRoot.appendingPathComponent("worktree", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: ompRoot.appendingPathComponent("agent/sessions/proj", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let bridge = OmpVfsBridge(
            ompConfigRoot: ompRoot,
            allowedWorktreeRoots: [worktreeRoot],
            protectedDBURL: dbDir
        )

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var sessionsCalls = 0
            var configPaths: [String] = []
            func incSessions() { lock.withLock { sessionsCalls += 1 } }
            func appendConfig(_ paths: [String]) { lock.withLock { configPaths.append(contentsOf: paths) } }
            func snapshot() -> (sessions: Int, configs: [String]) {
                lock.withLock { (sessionsCalls, configPaths) }
            }
        }
        let counts = CounterBox()
        bridge.onOmpSessionsMutated = { counts.incSessions() }
        bridge.onOmpConfigMutated = { paths in counts.appendConfig(paths) }

        let sessionFilePath = ompRoot.appendingPathComponent("agent/sessions/proj/sess.jsonl").path
        let sessionWriteRes = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": sessionFilePath,
                "contentBase64": Data("{\"type\":\"session\",\"id\":\"s1\"}\n".utf8).base64EncodedString(),
            ],
            worktreeRoot: worktreeRoot.path,
            canMutateWorktree: true
        )
        #expect(sessionWriteRes["ok"] as? Bool == true)

        try await Task.sleep(for: .milliseconds(450))
        let afterSession = counts.snapshot()
        #expect(afterSession.sessions == 1)
        #expect(afterSession.configs.isEmpty)

        let configFilePath = ompRoot.appendingPathComponent("agent/config.yml").path
        let configWriteRes = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": configFilePath,
                "contentBase64": Data("theme:\n  dark: titanium\n".utf8).base64EncodedString(),
            ],
            worktreeRoot: worktreeRoot.path,
            canMutateWorktree: true
        )
        #expect(configWriteRes["ok"] as? Bool == true)

        try await Task.sleep(for: .milliseconds(300))
        let afterConfig = counts.snapshot()
        #expect(afterConfig.sessions == 1)
        #expect(afterConfig.configs.count == 1)
        #expect(afterConfig.configs.first?.hasSuffix("/agent/config.yml") == true)
    }

    // MARK: - Raw TCP Test Helpers

    private func sendRawHTTP(port: UInt16, requestText: String) async throws -> String {
        let conn = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let queue = DispatchQueue(label: "omp.stats.test.raw")
        defer { conn.cancel() }

        return try await withCheckedThrowingContinuation { cont in
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: Data(requestText.utf8), completion: .contentProcessed { err in
                        if let err {
                            cont.resume(throwing: err)
                            return
                        }
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, rErr in
                            if let rErr {
                                cont.resume(throwing: rErr)
                                return
                            }
                            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                            cont.resume(returning: text)
                        }
                    })
                } else if case .failed(let err) = state {
                    cont.resume(throwing: err)
                }
            }
            conn.start(queue: queue)
        }
    }

    private func readFirstSSEFrame(port: UInt16) async throws -> String {
        let conn = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let queue = DispatchQueue(label: "omp.stats.test.sse")
        defer { conn.cancel() }

        return try await withCheckedThrowingContinuation { cont in
            let req = "GET /api/events HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAccept: text/event-stream\r\n\r\n"
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                        if let err {
                            cont.resume(throwing: err)
                            return
                        }
                        final class Accumulator: @unchecked Sendable {
                            var text = ""
                            var done = false
                        }
                        let acc = Accumulator()
                        @Sendable func readLoop() {
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, rErr in
                                if acc.done { return }
                                if let data, let chunk = String(data: data, encoding: .utf8) {
                                    acc.text += chunk
                                    if acc.text.contains("data: {") && acc.text.contains("\n\n") {
                                        acc.done = true
                                        cont.resume(returning: acc.text)
                                        return
                                    }
                                }
                                if let rErr {
                                    acc.done = true
                                    cont.resume(throwing: rErr)
                                    return
                                }
                                readLoop()
                            }
                        }
                        readLoop()
                    })
                } else if case .failed(let err) = state {
                    cont.resume(throwing: err)
                }
            }
            conn.start(queue: queue)
        }
    }
}
