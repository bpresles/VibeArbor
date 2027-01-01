import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M4 Orchestration & MemoryGovernor")
struct VibeArborCoreM4OrchestrationTests {
    private let gibibyte: UInt64 = 1_073_741_824

    // MARK: - MemoryGovernor FIFO & Concurrency Tiers

    @Test("8 GB tier caps concurrent omp tasks at 2, keeps 3rd queued at position 1, and auto-promotes to completion")
    func standard8GBQueueAndPromotion() async throws {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 4 * gibibyte }
        )
        #expect(governor.tier == .standard8GB)
        #expect(governor.maxHeavyWorkers == 2)

        let gate = OrchestrationGate()
        let transitionLog = TransitionRecorder()

        let coordinator = AgentOrchestrationCoordinator(
            memoryGovernor: governor,
            agentRunner: { session in
                await gate.enterRunner(sessionID: session.id)
                return OrchestratedAgentRunOutcome(
                    status: .completed,
                    outputSummary: "finished-\(session.workspaceName)"
                )
            }
        )
        await coordinator.setOnSessionStateChanged { summary in
            await transitionLog.record(summary)
        }

        let projectID = UUID()
        let s1 = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "task-1",
            branch: "feat/task-1",
            tags: ["omp"],
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Run worker 1"
        )
        let s2 = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "task-2",
            branch: "feat/task-2",
            tags: ["omp"],
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Run worker 2"
        )
        let s3 = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "task-3",
            branch: "feat/task-3",
            tags: ["omp"],
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Run worker 3"
        )

        // Wait until first 2 tasks have entered agentRunner and 3rd is queued at position 1.
        await gate.waitUntilRunningCount(equals: 2)
        await waitUntil {
            let third = await coordinator.readSession(id: s3.id)
            let queued = await governor.queuedWorkerCount()
            return third?.status == .queued && third?.queuePosition == 1 && queued == 1
        }

        let midSnapshot = await coordinator.snapshot()
        #expect(midSnapshot.memoryTier == .standard8GB)
        #expect(midSnapshot.maxHeavyWorkers == 2)
        #expect(midSnapshot.activeHeavyWorkers == 2)
        #expect(midSnapshot.queuedCount == 1)
        #expect(await gate.maxConcurrentObserved() <= 2)
        #expect(await governor.queuePosition(for: "agent-\(s3.id.uuidString)") == 1)

        let thirdWhileWaiting = await coordinator.readSession(id: s3.id)
        #expect(thirdWhileWaiting?.status == .queued)
        #expect(thirdWhileWaiting?.queuePosition == 1)

        // Free slot 1 -> task 3 must auto-promote into running.
        await gate.release(sessionID: s1.id)
        let settled1 = try await coordinator.waitForSession(id: s1.id, timeoutSeconds: 5)
        #expect(settled1.status == .completed)

        await gate.waitUntilEntered(sessionID: s3.id)
        #expect(await gate.maxConcurrentObserved() <= 2)

        // Release remaining running tasks.
        await gate.release(sessionID: s2.id)
        await gate.release(sessionID: s3.id)

        let settled2 = try await coordinator.waitForSession(id: s2.id, timeoutSeconds: 5)
        let settled3 = try await coordinator.waitForSession(id: s3.id, timeoutSeconds: 5)
        #expect(settled2.status == .completed)
        #expect(settled3.status == .completed)
        #expect(settled3.lastOutputSummary == "finished-task-3")

        #expect(await governor.activeWorkerCount() == 0)
        #expect(await governor.queuedWorkerCount() == 0)
        #expect(await gate.maxConcurrentObserved() == 2)

        let finalSnapshot = await coordinator.snapshot()
        #expect(finalSnapshot.activeHeavyWorkers == 0)
        #expect(finalSnapshot.queuedCount == 0)

        let s3Transitions = await transitionLog.statuses(for: s3.id)
        #expect(s3Transitions.contains(.queued))
        #expect(s3Transitions.contains(.running))
        #expect(s3Transitions.last == .completed)
    }

    @Test("12 GB (5 slots) and 16 GB tiers allow 5 concurrent heavy worker slots")
    func highAndMaxMemoryTiersAllowFiveConcurrentSlots() async {
        let tier12GB = MemoryGovernor(
            physicalMemoryBytes: 12 * gibibyte,
            availableMemoryProvider: { 7 * gibibyte }
        )
        #expect(tier12GB.tier == .high12PlusGB)
        #expect(tier12GB.maxHeavyWorkers == 5)

        for index in 1...5 {
            #expect(await tier12GB.acquireSlot(for: "slot-\(index)") == true)
        }
        #expect(await tier12GB.activeWorkerCount() == 5)
        #expect(await tier12GB.acquireSlot(for: "slot-6") == false)

        let tier16GB = MemoryGovernor(
            physicalMemoryBytes: 16 * gibibyte,
            availableMemoryProvider: { 10 * gibibyte }
        )
        #expect(tier16GB.tier == .max16PlusGB)
        #expect(tier16GB.maxHeavyWorkers >= 5)

        for index in 1...5 {
            #expect(await tier16GB.acquireSlot(for: "heavy-\(index)") == true)
        }
        #expect(await tier16GB.activeWorkerCount() == 5)
    }

    @Test("Cancelled queued waiter is removed cleanly without blocking or leaking the next waiter")
    func cancelledQueuedWaiterDoesNotLeakNextWaiter() async throws {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 4 * gibibyte }
        )

        #expect(await governor.acquireSlot(for: "w1") == true)
        #expect(await governor.acquireSlot(for: "w2") == true)

        let w3Task = Task {
            try await governor.acquireSlotOrWait(for: "w3")
        }
        await waitUntil {
            await governor.queuedWorkerCount() == 1
        }

        let w4Task = Task {
            try await governor.acquireSlotOrWait(for: "w4")
        }
        await waitUntil {
            await governor.queuedWorkerCount() == 2
        }

        #expect(await governor.queuePosition(for: "w3") == 1)
        #expect(await governor.queuePosition(for: "w4") == 2)

        w3Task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await w3Task.value
        }

        await waitUntil {
            await governor.queuedWorkerCount() == 1
        }
        #expect(await governor.queuePosition(for: "w3") == nil)
        #expect(await governor.queuePosition(for: "w4") == 1)

        await governor.releaseSlot(for: "w1")
        let acquiredW4 = try await w4Task.value
        #expect(acquiredW4 == true)
        #expect(await governor.queuedWorkerCount() == 0)
        #expect(await governor.activeWorkerIDs() == ["w2", "w4"])

        await governor.releaseSlot(for: "w2")
        await governor.releaseSlot(for: "w4")
        #expect(await governor.activeWorkerCount() == 0)
    }

    // MARK: - Idle Dev-Server Suspension & Memory Pressure

    @Test("Idle dev-server suspension suspends idle servers, keeps active ones running, and frees slots")
    func idleDevServerSuspensionAndPressure() async {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 256 * 1024 * 1024 }
        )
        #expect(await governor.isUnderMemoryPressure() == true)
        #expect(await governor.isUnderMemoryPressure(minimumHeadroomBytes: 128 * 1024 * 1024) == false)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(await governor.acquireSlot(for: "dev-idle") == true)
        #expect(await governor.acquireSlot(for: "dev-active") == true)

        await governor.registerDevServer(id: "dev-idle", port: 3000, now: t0)
        await governor.registerDevServer(id: "dev-active", port: 5173, now: t0)

        await governor.touchDevServerActivity(id: "dev-active", now: t0.addingTimeInterval(200))

        let suspended = await governor.suspendIdleDevServers(
            idleThresholdSeconds: 300,
            now: t0.addingTimeInterval(350)
        )
        #expect(suspended == ["dev-idle"])
        #expect(await governor.isDevServerSuspended(id: "dev-idle") == true)
        #expect(await governor.isDevServerSuspended(id: "dev-active") == false)
        #expect(await governor.suspendedDevServerCount() == 1)
        #expect(await governor.activeWorkerIDs() == ["dev-active"])

        // Touching a suspended server clears its suspended state; unregistering removes tracking.
        await governor.touchDevServerActivity(id: "dev-idle", now: t0.addingTimeInterval(400))
        #expect(await governor.isDevServerSuspended(id: "dev-idle") == false)
        #expect(await governor.suspendedDevServerCount() == 0)

        await governor.unregisterDevServer(id: "dev-idle")
        let suspendedAfterUnregister = await governor.suspendIdleDevServers(
            idleThresholdSeconds: 100,
            now: t0.addingTimeInterval(500)
        )
        #expect(suspendedAfterUnregister == ["dev-active"])
    }

    // MARK: - AgentOrchestrationCoordinator Lifecycle, Messaging, Timeout & Persistence

    @Test("Coordinator handles steer vs queue, wait timeout, closeSession cancellation, filtering, and DB persistence")
    func coordinatorMessagingTimeoutCloseAndPersistence() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m4-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dbURL = tempRoot.appendingPathComponent("orchestration.sqlite", isDirectory: false)
        let database = try VibeArborDatabase(databaseURL: dbURL)
        let projectID = UUID()
        try await database.upsertProject(
            ProjectRecord(
                id: projectID,
                name: "Paradev",
                rootPath: tempRoot.path,
                forgeKind: "github"
            )
        )

        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 4 * gibibyte }
        )
        let gate = OrchestrationGate()

        let coordinator = AgentOrchestrationCoordinator(
            memoryGovernor: governor,
            database: database,
            worktreeCreator: { name, _ in
                tempRoot.appendingPathComponent(name, isDirectory: true).path
            },
            agentRunner: { session in
                await gate.enterRunner(sessionID: session.id)
                return OrchestratedAgentRunOutcome(status: .completed, outputSummary: "done")
            }
        )

        // Input validation rejects traversal / control chars.
        await #expect(throws: OrchestrationError.invalidInput("Invalid workspace name '../bad': must not contain '/', '\\', '..', '.', NUL, or control characters.")) {
            _ = try await coordinator.createWorkspaceAndAgent(
                projectID: projectID,
                name: "../bad",
                branch: "main",
                tags: [],
                agentPresetID: "omp",
                kind: .chat,
                prompt: "hello"
            )
        }
        await #expect(throws: OrchestrationError.invalidInput("Branch name 'feat..evil' contains forbidden characters.")) {
            _ = try await coordinator.createWorkspaceAndAgent(
                projectID: projectID,
                name: "good-name",
                branch: "feat..evil",
                tags: [],
                agentPresetID: "omp",
                kind: .chat,
                prompt: "hello"
            )
        }

        let session = try await coordinator.createWorkspaceAndAgent(
            projectID: projectID,
            name: "alpha",
            branch: "feat/alpha",
            tags: ["ios", "m4"],
            agentPresetID: "omp",
            kind: .chat,
            prompt: "Build M4"
        )
        await gate.waitUntilEntered(sessionID: session.id)

        // Database persisted WorkspaceRecord & AgentSessionRecord.
        let persistedWorkspace = try await database.fetchWorkspace(id: session.workspaceID)
        let persistedSession = try await database.fetchAgentSession(id: session.id)
        #expect(persistedWorkspace?.name == "alpha")
        #expect(persistedSession?.state == OrchestratedAgentStatus.running.rawValue)

        // Send steer vs queue messages.
        let steerResult = try await coordinator.sendToSession(
            id: session.id,
            prompt: "Use swift-testing",
            mode: .steer
        )
        #expect(steerResult.steered == true)
        #expect(steerResult.queued == false)

        let queueResult = try await coordinator.sendToSession(
            id: session.id,
            prompt: "Run checks after",
            mode: .queue
        )
        #expect(queueResult.queued == true)
        #expect(queueResult.steered == false)

        let pending = await coordinator.pendingMessages(for: session.id)
        #expect(pending.count == 2)
        #expect(pending[0].prompt == "Use swift-testing")
        #expect(pending[0].mode == .steer)
        #expect(pending[1].prompt == "Run checks after")
        #expect(pending[1].mode == .queue)

        // List filtering & explain.
        #expect(await coordinator.listSessions(workspaceID: session.workspaceID).map(\.id) == [session.id])
        #expect(await coordinator.listSessions(tag: "ios").map(\.id) == [session.id])
        #expect(await coordinator.listSessions(tag: "nonexistent").isEmpty)
        let explanation = await coordinator.explainSession(id: session.id)
        #expect(explanation.contains("workspace=alpha"))
        #expect(explanation.contains("pendingMessages=2"))

        // waitForSession throws waitTimeout when runner stays blocked.
        await #expect(throws: OrchestrationError.waitTimeout(session.id)) {
            _ = try await coordinator.waitForSession(id: session.id, timeoutSeconds: 0.05)
        }

        // closeSession cancels, releases slot, and marks .cancelled.
        let closed = await coordinator.closeSession(id: session.id)
        #expect(closed?.status == .cancelled)
        #expect(await governor.activeWorkerCount() == 0)
        await gate.release(sessionID: session.id)

        let settled = try await coordinator.waitForSession(id: session.id, timeoutSeconds: 1)
        #expect(settled.status == .cancelled)

        // Settled session rejects follow-up sendToSession calls.
        await #expect(throws: OrchestrationError.invalidInput("Cannot send messages to a settled session (cancelled).")) {
            _ = try await coordinator.sendToSession(
                id: session.id,
                prompt: "Should fail",
                mode: .queue
            )
        }
    }

    @Test("Coordinator accepts multi-line prompts, drains pending messages, handles infinite wait timeout, and cleans up closeSession before start")
    func coordinatorMultilineDrainInfiniteWaitAndCloseBeforeStart() async throws {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 4 * gibibyte }
        )
        let gate = OrchestrationGate()
        let coordinator = AgentOrchestrationCoordinator(
            memoryGovernor: governor,
            agentRunner: { session in
                await gate.enterRunner(sessionID: session.id)
                return OrchestratedAgentRunOutcome(status: .completed, outputSummary: "completed")
            }
        )

        // 1. Multi-line prompt in sendToSession + drainPendingMessages + waitForSession(.infinity).
        let session = try await coordinator.createWorkspaceAndAgent(
            projectID: UUID(),
            name: "multiline-worker",
            branch: "feat/multiline",
            agentPresetID: "omp",
            kind: .chat,
            prompt: "Line 1\nLine 2\tindented"
        )
        await gate.waitUntilEntered(sessionID: session.id)

        let multiline = try await coordinator.sendToSession(
            id: session.id,
            prompt: "First line\nSecond line\r\nThird\tline",
            mode: .steer
        )
        #expect(multiline.steered == true)

        await #expect(throws: OrchestrationError.invalidInput("prompt contains forbidden control characters.")) {
            _ = try await coordinator.sendToSession(
                id: session.id,
                prompt: "bad\u{0007}bell",
                mode: .queue
            )
        }

        let drainedDirectly = await coordinator.drainPendingMessages(for: session.id)
        #expect(drainedDirectly.count == 1)
        #expect(drainedDirectly[0].prompt == "First line\nSecond line\r\nThird\tline")
        #expect(await coordinator.pendingMessages(for: session.id).isEmpty)

        // Send another follow-up so runSessionTask drains it before finalizing.
        _ = try await coordinator.sendToSession(
            id: session.id,
            prompt: "Follow-up before completion",
            mode: .queue
        )

        let waitTask = Task {
            try await coordinator.waitForSession(id: session.id, timeoutSeconds: .infinity)
        }
        await gate.release(sessionID: session.id)
        let settled = try await waitTask.value
        #expect(settled.status == .completed)
        #expect(settled.lastOutputSummary.contains("delivered 1 follow-up message(s)"))
        #expect(await coordinator.pendingMessages(for: session.id).isEmpty)

        await #expect(throws: OrchestrationError.invalidInput("Cannot send messages to a settled session (completed).")) {
            _ = try await coordinator.sendToSession(
                id: session.id,
                prompt: "Too late",
                mode: .steer
            )
        }

        // 2. Closing a session during initial .queued notification before workerTask starts leaves zero leaked slots/tasks.
        let runnerTracker = OrchestrationGate()
        let raceCoordinator = AgentOrchestrationCoordinator(
            memoryGovernor: governor,
            agentRunner: { session in
                await runnerTracker.enterRunner(sessionID: session.id)
                return OrchestratedAgentRunOutcome(status: .completed, outputSummary: "unexpected")
            }
        )
        await raceCoordinator.setOnSessionStateChanged { summary in
            if summary.status == .queued {
                _ = await raceCoordinator.closeSession(id: summary.id)
            }
        }

        let preCancelled = try await raceCoordinator.createWorkspaceAndAgent(
            projectID: UUID(),
            name: "cancel-before-start",
            branch: "feat/cancel-early",
            agentPresetID: "omp",
            kind: .terminal,
            prompt: "Should never start"
        )
        #expect(preCancelled.status == .cancelled)
        for _ in 0..<5 {
            await Task.yield()
        }
        #expect(await governor.activeWorkerCount() == 0)
        #expect(await governor.queuedWorkerCount() == 0)
        #expect(await runnerTracker.maxConcurrentObserved() == 0)
    }

    // MARK: - MetricKitTelemetryStore

    @Test("MetricKitTelemetryStore caps retained reports at 50 and sums Jetsam exits")
    func metricKitTelemetryStoreCapAndJetsamSum() async {
        let store = MetricKitTelemetryStore()

        for index in 1...60 {
            await store.recordManualReport(
                cumulativeMemoryResourceLimitExitCount: index % 2 == 0 ? 2 : 1,
                peakMemoryUsageBytes: UInt64(index) * 1_000_000,
                averageSuspendedMemoryBytes: 50_000_000,
                source: "test-\(index)"
            )
        }

        let all = await store.allReports()
        #expect(all.count == 50)
        #expect(all.first?.source == "test-11")
        #expect(all.last?.source == "test-60")
        #expect(await store.latestReport()?.source == "test-60")

        // Reports 11...60: 25 odd (1 each = 25) + 25 even (2 each = 50) = 75 total Jetsam exits.
        #expect(await store.totalJetsamExits() == 75)
    }

    // MARK: - InternalCLIRouter M4 Verbs

    @Test("InternalCLIRouter dispatches M4 orchestration verbs across aliases and rejects invalid subcommands with exit code 2")
    func internalCLIRouterM4Verbs() async {
        let recorded = RecordedCLICalls()

        let router = InternalCLIRouter(
            workspacesHandler: { args, _ in
                await recorded.append("workspaces:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "ws ok\n", stderr: "", updatedCwd: "/tmp")
            },
            terminalsActionHandler: { args, _ in
                await recorded.append("terminals:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "term ok\n", stderr: "", updatedCwd: "/tmp")
            },
            agentsHandler: { args, _ in
                await recorded.append("agents:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "agents ok\n", stderr: "", updatedCwd: "/tmp")
            },
            sessionsHandler: { args, _ in
                await recorded.append("sessions:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "sessions ok\n", stderr: "", updatedCwd: "/tmp")
            },
            snapshotHandler: { args, _ in
                await recorded.append("snapshot:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "snapshot ok\n", stderr: "", updatedCwd: "/tmp")
            },
            notificationsHandler: { args, _ in
                await recorded.append("notifications:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "notifications ok\n", stderr: "", updatedCwd: "/tmp")
            }
        )

        #expect((await router.execute(argv: ["varbor", "agents", "list"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["paradev", "snapshot"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["superset", "workspaces", "create", "feat-1"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "sessions", "send", "abc", "hi"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "notifications", "show"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "terminals", "read", "t1"], cwd: "/tmp")).exitCode == 0)

        let calls = await recorded.snapshot()
        #expect(calls == [
            "agents:list",
            "snapshot:",
            "workspaces:create feat-1",
            "sessions:send abc hi",
            "notifications:show",
            "terminals:read t1",
        ])

        let invalidInvocations: [[String]] = [
            ["varbor", "agents", "purge"],
            ["paradev", "workspaces", "destroy"],
            ["varbor", "sessions", "purge"],
            ["varbor", "notifications", "clear"],
            ["varbor", "terminals", "kill-all"],
        ]
        for argv in invalidInvocations {
            let result = await router.execute(argv: argv, cwd: "/tmp")
            #expect(result.exitCode == 2)
        }

        // Backward compatibility: default router without M4 handlers preserves help & list behavior.
        let defaultRouter = InternalCLIRouter()
        let help = await defaultRouter.execute(argv: ["varbor", "help"], cwd: "/tmp")
        #expect(help.exitCode == 0)
        #expect(help.stdout.contains("agents <list|create|wait|explain>"))
        #expect(help.stdout.contains("snapshot"))
        #expect(help.stdout.contains("sessions <list|read|send|close>"))
        #expect((await defaultRouter.execute(argv: ["varbor", "terminals", "list"], cwd: "/tmp")).exitCode == 0)
    }

    @Test("InternalCLIRouter intercepts help/--help/-h, normalizes remove/show aliases, and forwards payload --help")
    func internalCLIRouterHelpInterceptionAndNormalization() async {
        let recorded = RecordedCLICalls()
        let router = InternalCLIRouter(
            panesHandler: { args, cwd in
                await recorded.append("panes:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "panes ok\n", stderr: "", updatedCwd: cwd)
            },
            tasksHandler: { args, cwd in
                await recorded.append("tasks:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "tasks ok\n", stderr: "", updatedCwd: cwd)
            },
            workspacesHandler: { args, cwd in
                await recorded.append("workspaces:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "ws ok\n", stderr: "", updatedCwd: cwd)
            },
            terminalsActionHandler: { args, cwd in
                await recorded.append("terminals:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "term ok\n", stderr: "", updatedCwd: cwd)
            },
            sessionsHandler: { args, cwd in
                await recorded.append("sessions:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "sessions ok\n", stderr: "", updatedCwd: cwd)
            },
            notificationsHandler: { args, cwd in
                await recorded.append("notifications:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "notifications ok\n", stderr: "", updatedCwd: cwd)
            },
            devServerHandler: { args, cwd in
                await recorded.append("dev-server:\(args.joined(separator: " "))")
                return ShellExecutionResult(exitCode: 0, stdout: "dev ok\n", stderr: "", updatedCwd: cwd)
            }
        )

        // Domain and action help
        let helpPanes = await router.execute(argv: ["varbor", "help", "panes"], cwd: "/tmp")
        #expect(helpPanes.exitCode == 0)
        #expect(helpPanes.stdout.contains("panes <subcommand>"))

        let helpPanesClose = await router.execute(argv: ["varbor", "help", "panes", "close"], cwd: "/tmp")
        #expect(helpPanesClose.exitCode == 0)
        #expect(helpPanesClose.stdout.contains("panes close"))

        let dashHelpPanes = await router.execute(argv: ["varbor", "--help", "panes"], cwd: "/tmp")
        #expect(dashHelpPanes.exitCode == 0)
        #expect(dashHelpPanes.stdout == helpPanes.stdout)

        let helpBogus = await router.execute(argv: ["varbor", "help", "bogus"], cwd: "/tmp")
        #expect(helpBogus.exitCode == 2)
        #expect(helpBogus.stderr.contains("Unknown help topic 'bogus'"))

        let helpUnknownAction = await router.execute(argv: ["varbor", "help", "panes", "bogus"], cwd: "/tmp")
        #expect(helpUnknownAction.exitCode == 2)

        // --help on actions must NOT invoke handler
        let panesCloseHelp = await router.execute(argv: ["varbor", "panes", "close", "--help"], cwd: "/tmp")
        #expect(panesCloseHelp.exitCode == 0)
        #expect(panesCloseHelp.stdout.contains("panes close"))

        let devServerHelp = await router.execute(argv: ["varbor", "dev-server", "--help"], cwd: "/tmp")
        #expect(devServerHelp.exitCode == 0)
        #expect(devServerHelp.stdout.contains("dev-server <subcommand>"))

        let terminalsSendHelp = await router.execute(argv: ["varbor", "terminals", "send", "--help"], cwd: "/tmp")
        #expect(terminalsSendHelp.exitCode == 0)
        #expect(terminalsSendHelp.stdout.contains("terminals send"))

        let snapshotHelp = await router.execute(argv: ["varbor", "snapshot", "--help"], cwd: "/tmp")
        #expect(snapshotHelp.exitCode == 0)
        #expect(snapshotHelp.stdout.contains("snapshot"))

        let sshHelp = await router.execute(argv: ["varbor", "ssh", "--help"], cwd: "/tmp")
        #expect(sshHelp.exitCode == 0)
        #expect(sshHelp.stdout.contains("ssh list"))

        #expect(await recorded.snapshot().isEmpty)

        // Payload --help IS forwarded for `terminals send <uuid> ls --help`
        let uuid = UUID().uuidString
        let forwardSend = await router.execute(argv: ["varbor", "terminals", "send", uuid, "ls", "--help"], cwd: "/tmp")
        #expect(forwardSend.exitCode == 0)

        // Alias normalization and defaults
        #expect((await router.execute(argv: ["varbor", "workspaces", "remove", "ws-1"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "tasks", "remove", "task-1"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "notifications", "send", "Build", "done"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "notifications"], cwd: "/tmp")).exitCode == 0)
        #expect((await router.execute(argv: ["varbor", "sessions"], cwd: "/tmp")).exitCode == 0)

        let calls = await recorded.snapshot()
        #expect(calls == [
            "terminals:send \(uuid) ls --help",
            "workspaces:delete ws-1",
            "tasks:delete task-1",
            "notifications:send Build done",
            "notifications:send",
            "sessions:list",
        ])
    }

    // MARK: - Helpers

    private func waitUntil(
        timeoutSeconds: TimeInterval = 5,
        condition: @Sendable () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

// MARK: - Test Doubles

private actor OrchestrationGate {
    private var activeIDs: Set<UUID> = []
    private var enteredIDs: Set<UUID> = []
    private var maxConcurrent: Int = 0
    private var releaseContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var preReleasedIDs: Set<UUID> = []

    func enterRunner(sessionID: UUID) async {
        enteredIDs.insert(sessionID)
        activeIDs.insert(sessionID)
        if activeIDs.count > maxConcurrent {
            maxConcurrent = activeIDs.count
        }
        defer {
            activeIDs.remove(sessionID)
        }

        if preReleasedIDs.remove(sessionID) != nil {
            return
        }

        await withCheckedContinuation { continuation in
            releaseContinuations[sessionID] = continuation
        }
    }

    func release(sessionID: UUID) {
        if let continuation = releaseContinuations.removeValue(forKey: sessionID) {
            continuation.resume()
        } else {
            preReleasedIDs.insert(sessionID)
        }
    }

    func waitUntilRunningCount(equals target: Int) async {
        while activeIDs.count < target {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func waitUntilEntered(sessionID: UUID) async {
        while !enteredIDs.contains(sessionID) {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func maxConcurrentObserved() -> Int {
        maxConcurrent
    }
}

private actor TransitionRecorder {
    private var transitions: [UUID: [OrchestratedAgentStatus]] = [:]

    func record(_ summary: OrchestratedSessionSummary) {
        transitions[summary.id, default: []].append(summary.status)
    }

    func statuses(for sessionID: UUID) -> [OrchestratedAgentStatus] {
        transitions[sessionID] ?? []
    }
}

private actor RecordedCLICalls {
    private var entries: [String] = []

    func append(_ entry: String) {
        entries.append(entry)
    }

    func snapshot() -> [String] {
        entries
    }
}
