import Darwin
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M3 Storage, Config, and FileProvider Filter")
struct VibeArborCoreM3StorageTests {

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - VibeArborDatabase

    @Test("VibeArborDatabase opens in WAL mode and performs CRUD + cascade + SQL injection safety across all 7 tables")
    func databaseWALAndAllSevenTablesCRUD() async throws {
        let tempRoot = try makeTempDirectory(prefix: "vibearbor-db-test")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        let db = try VibeArborDatabase(appGroupContainer: container)

        let mode = await db.journalMode()
        #expect(mode.lowercased() == "wal")

        let now = Date(timeIntervalSince1970: 1_760_000_000)

        // 1. Projects (including SQL injection payload)
        let maliciousName = "'; DROP TABLE projects; --"
        let project = ProjectRecord(
            name: maliciousName,
            rootPath: "\(tempRoot.path)/repos/demo",
            forgeKind: "github",
            forgeBaseURL: "https://github.com",
            remoteURL: "git@github.com:org/demo.git",
            defaultBranch: "main",
            createdAt: now
        )
        try await db.upsertProject(project)

        let fetchedProject = try await db.fetchProject(id: project.id)
        #expect(fetchedProject == project)
        #expect(try await db.listProjects() == [project])

        let updatedProject = ProjectRecord(
            id: project.id,
            name: maliciousName,
            rootPath: project.rootPath,
            forgeKind: "gitea",
            forgeBaseURL: "https://git.example.com",
            remoteURL: project.remoteURL,
            defaultBranch: "develop",
            createdAt: now
        )
        try await db.upsertProject(updatedProject)
        #expect(try await db.fetchProject(id: project.id)?.forgeKind == "gitea")

        // 2. Workspaces
        let parentWorkspace = WorkspaceRecord(
            projectID: project.id,
            name: "main-wt",
            branch: "main",
            worktreePath: "\(tempRoot.path)/worktrees/main-wt",
            tagsJSON: "[\"primary\"]",
            allowLANServer: false,
            setupStatus: "ready",
            createdAt: now
        )
        let childWorkspace = WorkspaceRecord(
            projectID: project.id,
            parentWorkspaceID: parentWorkspace.id,
            name: "feat-m3",
            branch: "feat/m3",
            prNumber: 42,
            worktreePath: "\(tempRoot.path)/worktrees/feat-m3",
            tagsJSON: "[\"feature\"]",
            allowLANServer: true,
            setupStatus: "pending",
            createdAt: now.addingTimeInterval(1)
        )
        try await db.upsertWorkspace(parentWorkspace)
        try await db.upsertWorkspace(childWorkspace)

        #expect(try await db.fetchWorkspace(id: childWorkspace.id) == childWorkspace)
        #expect(try await db.listWorkspaces(projectID: project.id) == [parentWorkspace, childWorkspace])

        // 3. Scene Layouts
        let sceneLayout = SceneLayoutRecord(
            sceneID: "scene-main-1",
            activeWorkspaceID: childWorkspace.id,
            mainTabsJSON: "[{\"kind\":\"terminal\"}]",
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarTabsJSON: "[{\"kind\":\"diff\"}]",
            updatedAt: now
        )
        try await db.upsertSceneLayout(sceneLayout)
        #expect(try await db.fetchSceneLayout(sceneID: "scene-main-1") == sceneLayout)
        #expect(try await db.listSceneLayouts() == [sceneLayout])

        // 4. Agent Sessions
        let providerID = UUID()
        let session = AgentSessionRecord(
            workspaceID: childWorkspace.id,
            mode: "acp",
            providerID: providerID,
            modelID: "claude-sonnet",
            state: "running",
            transcriptPath: "/tmp/transcript.jsonl",
            updatedAt: now
        )
        try await db.upsertAgentSession(session)
        #expect(try await db.fetchAgentSession(id: session.id) == session)
        #expect(try await db.listAgentSessions(workspaceID: childWorkspace.id) == [session])

        // 5. Terminals
        let terminal = TerminalRecord(
            workspaceID: childWorkspace.id,
            title: "dev-server",
            cwd: childWorkspace.worktreePath,
            workerUUID: "worker-123",
            listeningPortsJSON: "[3000]",
            scrollbackPath: "/tmp/scrollback.bin",
            createdAt: now
        )
        try await db.upsertTerminal(terminal)
        #expect(try await db.fetchTerminal(id: terminal.id) == terminal)
        #expect(try await db.listTerminals(workspaceID: childWorkspace.id) == [terminal])

        // 6. Tasks
        let task = TaskRecord(
            projectID: project.id,
            workspaceID: childWorkspace.id,
            title: "Implement M3",
            description: "SQLite WAL + TOML + FileProvider",
            status: .inProgress,
            dependenciesJSON: "[]",
            updatedAt: now
        )
        try await db.upsertTask(task)
        #expect(try await db.fetchTask(id: task.id) == task)
        #expect(try await db.listTasks(projectID: project.id) == [task])
        #expect(try await db.listAllTasks() == [task])

        // 7. Local Pages
        let page = LocalPageRecord(
            slug: "preview-m3",
            workspaceID: childWorkspace.id,
            title: "Preview Page",
            directoryPath: "\(childWorkspace.worktreePath)/dist",
            entryFile: "index.html",
            createdAt: now
        )
        try await db.upsertLocalPage(page)
        #expect(try await db.fetchLocalPage(slug: "preview-m3") == page)
        #expect(try await db.listLocalPages(workspaceID: childWorkspace.id) == [page])
        #expect(try await db.listLocalPages() == [page])

        // Deleting childWorkspace cascades agent_sessions, terminals, local_pages and nulls scene_layouts/tasks workspaceID
        try await db.deleteWorkspace(id: childWorkspace.id)
        #expect(try await db.fetchWorkspace(id: childWorkspace.id) == nil)
        #expect(try await db.fetchAgentSession(id: session.id) == nil)
        #expect(try await db.fetchTerminal(id: terminal.id) == nil)
        #expect(try await db.fetchLocalPage(slug: "preview-m3") == nil)
        #expect(try await db.fetchSceneLayout(sceneID: "scene-main-1")?.activeWorkspaceID == nil)
        #expect(try await db.fetchTask(id: task.id)?.workspaceID == nil)

        // Direct deletes
        try await db.deleteSceneLayout(sceneID: "scene-main-1")
        #expect(try await db.fetchSceneLayout(sceneID: "scene-main-1") == nil)

        try await db.deleteTask(id: task.id)
        #expect(try await db.fetchTask(id: task.id) == nil)

        // Re-insert task then delete project to verify project cascade
        let cascadeTask = TaskRecord(projectID: project.id, title: "Cascade Check", status: .todo, updatedAt: now)
        try await db.upsertTask(cascadeTask)
        try await db.deleteProject(id: project.id)
        #expect(try await db.fetchProject(id: project.id) == nil)
        #expect(try await db.fetchWorkspace(id: parentWorkspace.id) == nil)
        #expect(try await db.fetchTask(id: cascadeTask.id) == nil)

        await db.close()
    }

    @Test("VibeArborDatabase.upsertLocalPage updates existing slug when called with a new UUID")
    func upsertLocalPageReusesSlugOnConflict() async throws {
        let tempRoot = try makeTempDirectory(prefix: "vibearbor-db-slug-test")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        let db = try VibeArborDatabase(appGroupContainer: container)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let originalID = UUID()
        let firstPage = LocalPageRecord(
            id: originalID,
            slug: "shared-preview",
            workspaceID: nil,
            title: "First Title",
            directoryPath: "\(tempRoot.path)/pages/v1",
            entryFile: "index.html",
            createdAt: now
        )
        try await db.upsertLocalPage(firstPage)

        let republishedPage = LocalPageRecord(
            id: UUID(),
            slug: "shared-preview",
            workspaceID: nil,
            title: "Updated Title",
            directoryPath: "\(tempRoot.path)/pages/v2",
            entryFile: "app.html",
            createdAt: now.addingTimeInterval(60)
        )
        try await db.upsertLocalPage(republishedPage)

        let fetched = try #require(try await db.fetchLocalPage(slug: "shared-preview"))
        #expect(fetched.id == originalID)
        #expect(fetched.title == "Updated Title")
        #expect(fetched.directoryPath == "\(tempRoot.path)/pages/v2")
        #expect(fetched.entryFile == "app.html")
        #expect(fetched.createdAt == now.addingTimeInterval(60))
        #expect(try await db.listLocalPages().count == 1)

        await db.close()
    }

    // MARK: - ConfigTomlParser

    @Test("ConfigTomlParser enforces priority .vibearbor > .paradev > .superset and merges config.local.toml")
    func configTomlPriorityAndLocalMerge() throws {
        let repoRoot = try makeTempDirectory(prefix: "vibearbor-toml-priority")
        defer { try? FileManager.default.removeItem(at: repoRoot) }

        let supersetDir = repoRoot.appendingPathComponent(".superset", isDirectory: true)
        let paradevDir = repoRoot.appendingPathComponent(".paradev", isDirectory: true)
        let vibearborDir = repoRoot.appendingPathComponent(".vibearbor", isDirectory: true)
        try FileManager.default.createDirectory(at: supersetDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paradevDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vibearborDir, withIntermediateDirectories: true)

        try "[setup]\nrun = \"echo superset\"\n".write(
            to: supersetDir.appendingPathComponent("config.toml"),
            atomically: true,
            encoding: .utf8
        )
        try "[setup]\nrun = \"echo paradev\"\n".write(
            to: paradevDir.appendingPathComponent("config.toml"),
            atomically: true,
            encoding: .utf8
        )

        // When .vibearbor does not have config.toml yet, .paradev wins over .superset
        let paradevLoaded = try #require(try ConfigTomlParser.load(from: repoRoot))
        #expect(paradevLoaded.source == .paradev)
        #expect(paradevLoaded.setup?.run == ["echo paradev"])

        // Adding .vibearbor/config.toml + config.local.toml makes .vibearbor win
        try """
        [install]
        run = "bun install"
        cwd = "apps/web"

        [setup]
        run = [
          "bun run db:migrate",
          "bun run build",
        ]
        cwd = "apps/web"
        """.write(
            to: vibearborDir.appendingPathComponent("config.toml"),
            atomically: true,
            encoding: .utf8
        )
        try """
        [setup]
        run = ["bun run dev:seed"]
        """.write(
            to: vibearborDir.appendingPathComponent("config.local.toml"),
            atomically: true,
            encoding: .utf8
        )

        let vibearborLoaded = try #require(try ConfigTomlParser.load(from: repoRoot))
        #expect(vibearborLoaded.source == .vibearbor)
        #expect(vibearborLoaded.install == CommandSectionConfig(run: ["bun install"], cwd: "apps/web"))
        #expect(vibearborLoaded.setup == CommandSectionConfig(run: ["bun run dev:seed"], cwd: "apps/web"))
    }

    @Test("ConfigTomlParser parses multiline arrays, [setup.local] overrides, terminals, and ports")
    func configTomlSectionsAndOverrides() throws {
        let baseToml = """
        # Workspace configuration
        [install]
        run = [
          "bun install", # inline comment
          'echo "done"',
        ]
        cwd = "packages/api"

        [setup]
        run = "bun run setup"
        cwd = "packages/api"

        [setup.local]
        run = ["bun run setup:ios"]

        [archive]
        run = ["rm -rf .next"]

        [terminals.dev_server]
        run = "bun run dev"
        cwd = "apps/web"
        default = true

        [ports.web_app]
        default = 3000
        label = "Next.js #1"
        preview = true
        """

        let parsed = try ConfigTomlParser.parse(toml: baseToml, source: .vibearbor)
        #expect(parsed.source == .vibearbor)
        #expect(parsed.install == CommandSectionConfig(run: ["bun install", "echo \"done\""], cwd: "packages/api"))
        #expect(parsed.setup == CommandSectionConfig(run: ["bun run setup:ios"], cwd: "packages/api"))
        #expect(parsed.archive == CommandSectionConfig(run: ["rm -rf .next"], cwd: nil))
        #expect(parsed.terminals["dev_server"] == TerminalConfig(run: "bun run dev", cwd: "apps/web", isDefault: true))
        #expect(parsed.ports["web_app"] == PortConfig(defaultPort: 3000, label: "Next.js #1", preview: true))
    }

    @Test("ConfigTomlParser rejects unknown keys and invalid terminal/port identifiers")
    func configTomlRejectsInvalidKeysAndNames() throws {
        let unknownKeyToml = """
        [setup]
        run = "echo hi"
        bogus = true
        """
        #expect(throws: ConfigTomlError.self) {
            try ConfigTomlParser.parse(toml: unknownKeyToml, source: .vibearbor)
        }

        let badTerminalNameToml = """
        [terminals.Invalid-Name]
        run = "bun dev"
        """
        #expect(throws: ConfigTomlError.self) {
            try ConfigTomlParser.parse(toml: badTerminalNameToml, source: .vibearbor)
        }

        let badPortNameToml = """
        [ports.99bottles]
        default = 8080
        """
        #expect(throws: ConfigTomlError.self) {
            try ConfigTomlParser.parse(toml: badPortNameToml, source: .vibearbor)
        }
    }

    // MARK: - WorkspaceSetupRunner

    @Test("WorkspaceSetupRunner executes install then setup, injects dual env vars, and neutralizes docker compose")
    func setupRunnerOrderEnvAndDockerNeutralization() async throws {
        let worktreeURL = try makeTempDirectory(prefix: "vibearbor-worktree")
        defer { try? FileManager.default.removeItem(at: worktreeURL) }

        let subDir = worktreeURL.appendingPathComponent("apps/web", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let config = WorkspaceConfig(
            source: .vibearbor,
            install: CommandSectionConfig(run: ["bun install", "   "], cwd: nil),
            setup: CommandSectionConfig(
                run: ["docker compose up -d", "echo ready && docker-compose ps", "bun run migrate"],
                cwd: "apps/web"
            )
        )

        let workspaceID = UUID()
        let context = WorkspaceSetupContext(
            workspaceID: workspaceID,
            workspaceName: "feat-m3",
            rootPath: "/repos/demo",
            worktreePath: worktreeURL.path
        )

        actor Recorder {
            var calls: [(command: String, cwd: String, env: [String: String])] = []
            func record(command: String, cwd: String, env: [String: String]) {
                calls.append((command, cwd, env))
            }
            func allCalls() -> [(command: String, cwd: String, env: [String: String])] {
                calls
            }
        }
        let recorder = Recorder()

        let runner = WorkspaceSetupRunner { command, cwd, env in
            await recorder.record(command: command, cwd: cwd, env: env)
            return (0, "ok", "")
        }

        let result = try await runner.run(config: config, context: context)
        #expect(result.succeeded)
        #expect(result.source == .vibearbor)
        #expect(result.warnings.count == 2)
        #expect(result.warnings.allSatisfy { $0.contains("docker compose neutralized on iPadOS") })

        let executed = await recorder.allCalls()
        #expect(executed.count == 2)
        #expect(executed[0].command == "bun install")
        #expect(executed[0].cwd == worktreeURL.standardizedFileURL.path)
        #expect(executed[1].command == "bun run migrate")
        #expect(executed[1].cwd == subDir.standardizedFileURL.path)

        let env = executed[0].env
        #expect(env["VIBEARBOR_ENV"] == "local")
        #expect(env["SUPERSET_ENV"] == "local")
        #expect(env["VIBEARBOR_WORKSPACE_NAME"] == "feat-m3")
        #expect(env["SUPERSET_WORKSPACE_NAME"] == "feat-m3")
        #expect(env["VIBEARBOR_ROOT_PATH"] == "/repos/demo")
        #expect(env["SUPERSET_ROOT_PATH"] == "/repos/demo")
        #expect(env["VIBEARBOR_WORKSPACE_ID"] == workspaceID.uuidString)
        #expect(env["SUPERSET_WORKSPACE_ID"] == workspaceID.uuidString)
    }

    @Test("WorkspaceSetupRunner rejects cwd escaping worktreePath")
    func setupRunnerRejectsEscapingCwd() async throws {
        let worktreeURL = try makeTempDirectory(prefix: "vibearbor-worktree-escape")
        defer { try? FileManager.default.removeItem(at: worktreeURL) }

        let config = WorkspaceConfig(
            source: .paradev,
            setup: CommandSectionConfig(run: ["pwd"], cwd: "../../outside")
        )
        let context = WorkspaceSetupContext(
            workspaceID: UUID(),
            workspaceName: "escape",
            rootPath: "/repos/demo",
            worktreePath: worktreeURL.path
        )

        let runner = WorkspaceSetupRunner { _, _, _ in (0, "", "") }
        await #expect(throws: WorkspaceSetupError.self) {
            try await runner.run(config: config, context: context)
        }
    }

    @Test("WorkspaceSetupRunner rejects non-existent child behind escaping symlink and neutralizes docker wrappers")
    func setupRunnerNonExistentSymlinkEscapeAndDockerWrappers() async throws {
        let sandbox = try makeTempDirectory(prefix: "vibearbor-worktree-symlink")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let worktreeURL = sandbox.appendingPathComponent("wt", isDirectory: true)
        let outsideURL = sandbox.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)

        let escapeLinkURL = worktreeURL.appendingPathComponent("escape-link", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: escapeLinkURL.path, withDestinationPath: outsideURL.path)

        #expect(throws: WorkspaceSetupError.self) {
            _ = try WorkspaceSetupRunner.resolveSafeWorkingDirectory(
                "escape-link/nonexistent-subdir",
                worktreePath: worktreeURL.path
            )
        }

        // Wrapper prefixes and subshells
        #expect(WorkspaceSetupRunner.containsDockerCommand("command docker compose up") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("sh -c \"docker compose up\"") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("bash -lc 'docker-compose up -d'") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("nohup docker compose up &") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("exec docker compose up") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("eval \"docker compose up\"") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("env FOO=1 docker compose up") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("(docker compose up)") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("echo $(docker compose up)") == true)
        #expect(WorkspaceSetupRunner.containsDockerCommand("echo \"$(docker-compose ps)\"") == true)

        // Benign non-executing commands must not trigger neutralization
        #expect(WorkspaceSetupRunner.containsDockerCommand("echo \"docker compose up\"") == false)
        #expect(WorkspaceSetupRunner.containsDockerCommand("command -v docker") == false)
        #expect(WorkspaceSetupRunner.containsDockerCommand("bun run build") == false)
    }

    // MARK: - FileProviderPathFilter

    @Test("FileProviderPathFilter excludes caches/db, rejects traversal & symlink escapes, and clones files")
    func fileProviderPathFilterAndCloneFallback() throws {
        let sandbox = try makeTempDirectory(prefix: "vibearbor-fp-filter")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let outside = try makeTempDirectory(prefix: "vibearbor-fp-outside")
        defer { try? FileManager.default.removeItem(at: outside) }

        let container = AppGroupContainer(rootURL: sandbox, isUsingFallback: true)
        let layout = try container.prepareDirectoryLayout()

        // Exclusion rules
        #expect(FileProviderPathFilter.isExcluded(relativePath: "node_modules/pkg/index.js") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "repos/demo/node_modules/foo.js") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "repos/demo/.git/objects/ab/cd") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "repos/demo/.git/logs/HEAD") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: ".bun/install/cache/pkg") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "db/vibearbor.sqlite") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "tmp/scratch.txt") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "repos/demo/.DS_Store") == true)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "repos/demo/src/index.ts") == false)
        #expect(FileProviderPathFilter.isExcluded(relativePath: "repos/demo/src/db/schema.ts") == false)

        // Create allowed file
        let indexURL = layout.repos.appendingPathComponent("demo/src/index.ts", isDirectory: false)
        try FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = Data("export const ready = true;\n".utf8)
        try payload.write(to: indexURL)

        let allowedRoots = [layout.internalRoot]
        let resolvedIndex = FileProviderPathFilter.resolveSafeURL(
            relativePath: "repos/demo/src/index.ts",
            inside: allowedRoots
        )
        #expect(resolvedIndex?.standardizedFileURL == indexURL.resolvingSymlinksInPath().standardizedFileURL)

        // Reject traversal & excluded paths
        #expect(FileProviderPathFilter.resolveSafeURL(relativePath: "../db/vibearbor.sqlite", inside: allowedRoots) == nil)
        #expect(FileProviderPathFilter.resolveSafeURL(relativePath: "db/vibearbor.sqlite", inside: allowedRoots) == nil)
        #expect(FileProviderPathFilter.resolveSafeURL(relativePath: "/etc/passwd", inside: allowedRoots) == nil)
        #expect(FileProviderPathFilter.resolveSafeURL(relativePath: "repos/demo\0.ts", inside: allowedRoots) == nil)

        // Reject symlink escape outside allowedRoots
        let secretOutsideURL = outside.appendingPathComponent("secret.txt", isDirectory: false)
        try Data("top-secret".utf8).write(to: secretOutsideURL)

        let escapeLinkURL = layout.repos.appendingPathComponent("demo/escape-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: escapeLinkURL.path, withDestinationPath: outside.path)
        #expect(
            FileProviderPathFilter.resolveSafeURL(
                relativePath: "repos/demo/escape-dir/secret.txt",
                inside: allowedRoots
            ) == nil
        )

        // Copy / clone fallback test
        let clonedURL = layout.worktrees.appendingPathComponent("wt-1/src/index.ts", isDirectory: false)
        try FileProviderPathFilter.copyFileWithCloneFallback(from: indexURL, to: clonedURL)
        #expect(try Data(contentsOf: clonedURL) == payload)
    }

    @Test("FileProviderPathFilter.resolveSafeParentAndLeafURL blocks escaping leaf symlinks and keeps in-root symlinks unresolved")
    func fileProviderResolveSafeParentAndLeafURL() throws {
        let sandbox = try makeTempDirectory(prefix: "vibearbor-fp-leaf-symlink")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let container = AppGroupContainer(rootURL: sandbox, isUsingFallback: true)
        let layout = try container.prepareDirectoryLayout()

        let demoDir = layout.repos.appendingPathComponent("demo", isDirectory: true)
        let srcDir = demoDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let targetFile = srcDir.appendingPathComponent("index.ts", isDirectory: false)
        try Data("export const ok = true;\n".utf8).write(to: targetFile)

        // Create db/vibearbor.sqlite and an escaping symlink repos/demo/leak -> ../../db/vibearbor.sqlite
        let dbFile = layout.db.appendingPathComponent("vibearbor.sqlite", isDirectory: false)
        try Data("sqlite".utf8).write(to: dbFile)
        let leakLink = demoDir.appendingPathComponent("leak", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: leakLink.path, withDestinationPath: "../../db/vibearbor.sqlite")

        #expect(
            FileProviderPathFilter.resolveSafeParentAndLeafURL(
                relativePath: "demo/leak",
                inside: [layout.repos]
            ) == nil
        )

        // Create an in-root symlink repos/demo/inroot -> src/index.ts and verify leaf remains unresolved
        let inRootLink = demoDir.appendingPathComponent("inroot", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: inRootLink.path, withDestinationPath: "src/index.ts")

        let resolvedInRoot = try #require(
            FileProviderPathFilter.resolveSafeParentAndLeafURL(
                relativePath: "demo/inroot",
                inside: [layout.repos]
            )
        )
        #expect(resolvedInRoot.lastPathComponent == "inroot")

        var statInfo = stat()
        #expect(lstat(resolvedInRoot.path, &statInfo) == 0)
        #expect((statInfo.st_mode & S_IFMT) == S_IFLNK)
    }
}
