import Foundation
import SQLite3
import VibeArborContracts

public enum VibeArborDatabaseError: Error, LocalizedError, Sendable, Equatable {
    case openFailed(path: String, code: Int32, message: String)
    case prepareFailed(code: Int32, message: String)
    case stepFailed(code: Int32, message: String)
    case bindFailed(code: Int32, message: String)
    case closed
    case corruptRow(table: String, column: String)

    public var errorDescription: String? {
        switch self {
        case let .openFailed(path, code, message):
            return "Failed to open SQLite database at '\(path)' (code \(code)): \(message)"
        case let .prepareFailed(code, message):
            return "Failed to prepare SQLite statement (code \(code)): \(message)"
        case let .stepFailed(code, message):
            return "Failed to execute SQLite statement (code \(code)): \(message)"
        case let .bindFailed(code, message):
            return "Failed to bind SQLite parameter (code \(code)): \(message)"
        case .closed:
            return "The SQLite database connection has been closed."
        case let .corruptRow(table, column):
            return "Corrupt SQLite row in table '\(table)', column '\(column)'."
        }
    }
}

/// Actor-isolated SQLite WAL persistence layer for VibeArbor state.
public actor VibeArborDatabase {
    private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private nonisolated(unsafe) var db: OpaquePointer?

    public let databaseURL: URL

    /// Opens or creates the SQLite database at `databaseURL` with WAL mode and foreign keys enabled.
    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        let parentDirectory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let openedHandle = handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            if let handle {
                sqlite3_close_v2(handle)
            }
            throw VibeArborDatabaseError.openFailed(path: databaseURL.path, code: rc, message: message)
        }

        self.db = openedHandle

        do {
            try Self.configurePragmas(on: openedHandle)
            try Self.runMigrations(on: openedHandle)
        } catch {
            sqlite3_close_v2(openedHandle)
            self.db = nil
            throw error
        }
    }

    /// Convenience initializer targeting `<AppGroup>/VibeArborInternal.noindex/db/vibearbor.sqlite`.
    public init(appGroupContainer: AppGroupContainer = AppGroupContainer()) throws {
        let layout = try appGroupContainer.prepareDirectoryLayout()
        let url = layout.db.appendingPathComponent("vibearbor.sqlite", isDirectory: false)
        try self.init(databaseURL: url)
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    /// Explicitly closes the underlying SQLite connection.
    public func close() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    /// Returns the active SQLite journal mode (for example `"wal"`).
    public func journalMode() -> String {
        guard let db else { return "" }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return ""
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let cString = sqlite3_column_text(statement, 0) else {
            return ""
        }
        return String(cString: cString)
    }

    // MARK: - Projects

    public func upsertProject(_ project: ProjectRecord) throws {
        let sql = """
            INSERT INTO projects (
                id, name, root_path, forge_kind, forge_base_url, remote_url, default_branch, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                root_path = excluded.root_path,
                forge_kind = excluded.forge_kind,
                forge_base_url = excluded.forge_base_url,
                remote_url = excluded.remote_url,
                default_branch = excluded.default_branch,
                created_at = excluded.created_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(project.id.uuidString, index: 1, in: stmt)
            try bindText(project.name, index: 2, in: stmt)
            try bindText(project.rootPath, index: 3, in: stmt)
            try bindText(project.forgeKind, index: 4, in: stmt)
            try bindOptionalText(project.forgeBaseURL, index: 5, in: stmt)
            try bindOptionalText(project.remoteURL, index: 6, in: stmt)
            try bindText(project.defaultBranch, index: 7, in: stmt)
            try bindDate(project.createdAt, index: 8, in: stmt)
        }
    }

    public func fetchProject(id: UUID) throws -> ProjectRecord? {
        let sql = """
            SELECT id, name, root_path, forge_kind, forge_base_url, remote_url, default_branch, created_at
            FROM projects
            WHERE id = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(id.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeProject(from: stmt) }
        ).first
    }

    public func listProjects() throws -> [ProjectRecord] {
        let sql = """
            SELECT id, name, root_path, forge_kind, forge_base_url, remote_url, default_branch, created_at
            FROM projects
            ORDER BY created_at ASC, id ASC;
            """
        return try executeQuery(sql, mapRow: { stmt in try decodeProject(from: stmt) })
    }

    public func deleteProject(id: UUID) throws {
        try executeUpdate("DELETE FROM projects WHERE id = ?;") { stmt in
            try bindText(id.uuidString, index: 1, in: stmt)
        }
    }

    // MARK: - Workspaces

    public func upsertWorkspace(_ workspace: WorkspaceRecord) throws {
        let sql = """
            INSERT INTO workspaces (
                id, project_id, parent_workspace_id, name, branch, pr_number,
                worktree_path, tags_json, allow_lan_server, setup_status, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                project_id = excluded.project_id,
                parent_workspace_id = excluded.parent_workspace_id,
                name = excluded.name,
                branch = excluded.branch,
                pr_number = excluded.pr_number,
                worktree_path = excluded.worktree_path,
                tags_json = excluded.tags_json,
                allow_lan_server = excluded.allow_lan_server,
                setup_status = excluded.setup_status,
                created_at = excluded.created_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(workspace.id.uuidString, index: 1, in: stmt)
            try bindText(workspace.projectID.uuidString, index: 2, in: stmt)
            try bindOptionalText(workspace.parentWorkspaceID?.uuidString, index: 3, in: stmt)
            try bindText(workspace.name, index: 4, in: stmt)
            try bindText(workspace.branch, index: 5, in: stmt)
            try bindOptionalInt(workspace.prNumber, index: 6, in: stmt)
            try bindText(workspace.worktreePath, index: 7, in: stmt)
            try bindText(workspace.tagsJSON, index: 8, in: stmt)
            try bindBool(workspace.allowLANServer, index: 9, in: stmt)
            try bindText(workspace.setupStatus, index: 10, in: stmt)
            try bindDate(workspace.createdAt, index: 11, in: stmt)
        }
    }

    public func fetchWorkspace(id: UUID) throws -> WorkspaceRecord? {
        let sql = """
            SELECT id, project_id, parent_workspace_id, name, branch, pr_number,
                   worktree_path, tags_json, allow_lan_server, setup_status, created_at
            FROM workspaces
            WHERE id = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(id.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeWorkspace(from: stmt) }
        ).first
    }

    public func listWorkspaces(projectID: UUID) throws -> [WorkspaceRecord] {
        let sql = """
            SELECT id, project_id, parent_workspace_id, name, branch, pr_number,
                   worktree_path, tags_json, allow_lan_server, setup_status, created_at
            FROM workspaces
            WHERE project_id = ?
            ORDER BY created_at ASC, id ASC;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(projectID.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeWorkspace(from: stmt) }
        )
    }

    public func deleteWorkspace(id: UUID) throws {
        try executeUpdate("DELETE FROM workspaces WHERE id = ?;") { stmt in
            try bindText(id.uuidString, index: 1, in: stmt)
        }
    }

    // MARK: - Scene Layouts

    public func upsertSceneLayout(_ layout: SceneLayoutRecord) throws {
        let sql = """
            INSERT INTO scene_layouts (
                scene_id, active_workspace_id, main_tabs_json, sidebar_open,
                sidebar_full_screen, sidebar_tabs_json, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(scene_id) DO UPDATE SET
                active_workspace_id = excluded.active_workspace_id,
                main_tabs_json = excluded.main_tabs_json,
                sidebar_open = excluded.sidebar_open,
                sidebar_full_screen = excluded.sidebar_full_screen,
                sidebar_tabs_json = excluded.sidebar_tabs_json,
                updated_at = excluded.updated_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(layout.sceneID, index: 1, in: stmt)
            try bindOptionalText(layout.activeWorkspaceID?.uuidString, index: 2, in: stmt)
            try bindText(layout.mainTabsJSON, index: 3, in: stmt)
            try bindBool(layout.sidebarOpen, index: 4, in: stmt)
            try bindBool(layout.sidebarFullScreen, index: 5, in: stmt)
            try bindText(layout.sidebarTabsJSON, index: 6, in: stmt)
            try bindDate(layout.updatedAt, index: 7, in: stmt)
        }
    }

    public func fetchSceneLayout(sceneID: String) throws -> SceneLayoutRecord? {
        let sql = """
            SELECT scene_id, active_workspace_id, main_tabs_json, sidebar_open,
                   sidebar_full_screen, sidebar_tabs_json, updated_at
            FROM scene_layouts
            WHERE scene_id = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(sceneID, index: 1, in: stmt) },
            mapRow: { stmt in try decodeSceneLayout(from: stmt) }
        ).first
    }

    public func listSceneLayouts() throws -> [SceneLayoutRecord] {
        let sql = """
            SELECT scene_id, active_workspace_id, main_tabs_json, sidebar_open,
                   sidebar_full_screen, sidebar_tabs_json, updated_at
            FROM scene_layouts
            ORDER BY updated_at DESC, scene_id ASC;
            """
        return try executeQuery(sql, mapRow: { stmt in try decodeSceneLayout(from: stmt) })
    }

    public func deleteSceneLayout(sceneID: String) throws {
        try executeUpdate("DELETE FROM scene_layouts WHERE scene_id = ?;") { stmt in
            try bindText(sceneID, index: 1, in: stmt)
        }
    }

    // MARK: - Agent Sessions

    public func upsertAgentSession(_ session: AgentSessionRecord) throws {
        let sql = """
            INSERT INTO agent_sessions (
                id, workspace_id, mode, provider_id, model_id, state, transcript_path, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                workspace_id = excluded.workspace_id,
                mode = excluded.mode,
                provider_id = excluded.provider_id,
                model_id = excluded.model_id,
                state = excluded.state,
                transcript_path = excluded.transcript_path,
                updated_at = excluded.updated_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(session.id.uuidString, index: 1, in: stmt)
            try bindText(session.workspaceID.uuidString, index: 2, in: stmt)
            try bindText(session.mode, index: 3, in: stmt)
            try bindOptionalText(session.providerID?.uuidString, index: 4, in: stmt)
            try bindOptionalText(session.modelID, index: 5, in: stmt)
            try bindText(session.state, index: 6, in: stmt)
            try bindOptionalText(session.transcriptPath, index: 7, in: stmt)
            try bindDate(session.updatedAt, index: 8, in: stmt)
        }
    }

    public func fetchAgentSession(id: UUID) throws -> AgentSessionRecord? {
        let sql = """
            SELECT id, workspace_id, mode, provider_id, model_id, state, transcript_path, updated_at
            FROM agent_sessions
            WHERE id = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(id.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeAgentSession(from: stmt) }
        ).first
    }

    public func listAgentSessions(workspaceID: UUID) throws -> [AgentSessionRecord] {
        let sql = """
            SELECT id, workspace_id, mode, provider_id, model_id, state, transcript_path, updated_at
            FROM agent_sessions
            WHERE workspace_id = ?
            ORDER BY updated_at DESC, id ASC;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(workspaceID.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeAgentSession(from: stmt) }
        )
    }

    public func deleteAgentSession(id: UUID) throws {
        try executeUpdate("DELETE FROM agent_sessions WHERE id = ?;") { stmt in
            try bindText(id.uuidString, index: 1, in: stmt)
        }
    }

    // MARK: - Terminals

    public func upsertTerminal(_ terminal: TerminalRecord) throws {
        let sql = """
            INSERT INTO terminals (
                id, workspace_id, title, cwd, worker_uuid, listening_ports_json, scrollback_path, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                workspace_id = excluded.workspace_id,
                title = excluded.title,
                cwd = excluded.cwd,
                worker_uuid = excluded.worker_uuid,
                listening_ports_json = excluded.listening_ports_json,
                scrollback_path = excluded.scrollback_path,
                created_at = excluded.created_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(terminal.id.uuidString, index: 1, in: stmt)
            try bindText(terminal.workspaceID.uuidString, index: 2, in: stmt)
            try bindText(terminal.title, index: 3, in: stmt)
            try bindText(terminal.cwd, index: 4, in: stmt)
            try bindOptionalText(terminal.workerUUID, index: 5, in: stmt)
            try bindText(terminal.listeningPortsJSON, index: 6, in: stmt)
            try bindOptionalText(terminal.scrollbackPath, index: 7, in: stmt)
            try bindDate(terminal.createdAt, index: 8, in: stmt)
        }
    }

    public func fetchTerminal(id: UUID) throws -> TerminalRecord? {
        let sql = """
            SELECT id, workspace_id, title, cwd, worker_uuid, listening_ports_json, scrollback_path, created_at
            FROM terminals
            WHERE id = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(id.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeTerminal(from: stmt) }
        ).first
    }

    public func listTerminals(workspaceID: UUID) throws -> [TerminalRecord] {
        let sql = """
            SELECT id, workspace_id, title, cwd, worker_uuid, listening_ports_json, scrollback_path, created_at
            FROM terminals
            WHERE workspace_id = ?
            ORDER BY created_at ASC, id ASC;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(workspaceID.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeTerminal(from: stmt) }
        )
    }

    public func deleteTerminal(id: UUID) throws {
        try executeUpdate("DELETE FROM terminals WHERE id = ?;") { stmt in
            try bindText(id.uuidString, index: 1, in: stmt)
        }
    }

    // MARK: - Tasks

    public func upsertTask(_ task: TaskRecord) throws {
        let sql = """
            INSERT INTO tasks (
                id, project_id, workspace_id, title, description, status, dependencies_json, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                project_id = excluded.project_id,
                workspace_id = excluded.workspace_id,
                title = excluded.title,
                description = excluded.description,
                status = excluded.status,
                dependencies_json = excluded.dependencies_json,
                updated_at = excluded.updated_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(task.id.uuidString, index: 1, in: stmt)
            try bindText(task.projectID.uuidString, index: 2, in: stmt)
            try bindOptionalText(task.workspaceID?.uuidString, index: 3, in: stmt)
            try bindText(task.title, index: 4, in: stmt)
            try bindText(task.description, index: 5, in: stmt)
            try bindText(task.status.rawValue, index: 6, in: stmt)
            try bindText(task.dependenciesJSON, index: 7, in: stmt)
            try bindDate(task.updatedAt, index: 8, in: stmt)
        }
    }

    public func fetchTask(id: UUID) throws -> TaskRecord? {
        let sql = """
            SELECT id, project_id, workspace_id, title, description, status, dependencies_json, updated_at
            FROM tasks
            WHERE id = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(id.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeTask(from: stmt) }
        ).first
    }

    public func listTasks(projectID: UUID) throws -> [TaskRecord] {
        let sql = """
            SELECT id, project_id, workspace_id, title, description, status, dependencies_json, updated_at
            FROM tasks
            WHERE project_id = ?
            ORDER BY updated_at DESC, id ASC;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(projectID.uuidString, index: 1, in: stmt) },
            mapRow: { stmt in try decodeTask(from: stmt) }
        )
    }

    public func listAllTasks() throws -> [TaskRecord] {
        let sql = """
            SELECT id, project_id, workspace_id, title, description, status, dependencies_json, updated_at
            FROM tasks
            ORDER BY updated_at DESC, id ASC;
            """
        return try executeQuery(sql, mapRow: { stmt in try decodeTask(from: stmt) })
    }

    public func deleteTask(id: UUID) throws {
        try executeUpdate("DELETE FROM tasks WHERE id = ?;") { stmt in
            try bindText(id.uuidString, index: 1, in: stmt)
        }
    }

    // MARK: - Local Pages

    public func upsertLocalPage(_ page: LocalPageRecord) throws {
        let sql = """
            INSERT INTO local_pages (
                id, slug, workspace_id, title, directory_path, entry_file, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(slug) DO UPDATE SET
                workspace_id = excluded.workspace_id,
                title = excluded.title,
                directory_path = excluded.directory_path,
                entry_file = excluded.entry_file,
                created_at = excluded.created_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(page.id.uuidString, index: 1, in: stmt)
            try bindText(page.slug, index: 2, in: stmt)
            try bindOptionalText(page.workspaceID?.uuidString, index: 3, in: stmt)
            try bindText(page.title, index: 4, in: stmt)
            try bindText(page.directoryPath, index: 5, in: stmt)
            try bindText(page.entryFile, index: 6, in: stmt)
            try bindDate(page.createdAt, index: 7, in: stmt)
        }
    }

    public func fetchLocalPage(slug: String) throws -> LocalPageRecord? {
        let sql = """
            SELECT id, slug, workspace_id, title, directory_path, entry_file, created_at
            FROM local_pages
            WHERE slug = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in try bindText(slug, index: 1, in: stmt) },
            mapRow: { stmt in try decodeLocalPage(from: stmt) }
        ).first
    }

    public func listLocalPages(workspaceID: UUID? = nil) throws -> [LocalPageRecord] {
        if let workspaceID {
            let sql = """
                SELECT id, slug, workspace_id, title, directory_path, entry_file, created_at
                FROM local_pages
                WHERE workspace_id = ?
                ORDER BY created_at ASC, id ASC;
                """
            return try executeQuery(
                sql,
                bind: { stmt in try bindText(workspaceID.uuidString, index: 1, in: stmt) },
                mapRow: { stmt in try decodeLocalPage(from: stmt) }
            )
        } else {
            let sql = """
                SELECT id, slug, workspace_id, title, directory_path, entry_file, created_at
                FROM local_pages
                ORDER BY created_at ASC, id ASC;
                """
            return try executeQuery(sql, mapRow: { stmt in try decodeLocalPage(from: stmt) })
        }
    }

    public func deleteLocalPage(id: UUID) throws {
        try executeUpdate("DELETE FROM local_pages WHERE id = ?;") { stmt in
            try bindText(id.uuidString, index: 1, in: stmt)
        }
    }

    // MARK: - Omp Key-Value Store

    public func getOmpKV(namespace: String, key: String) throws -> String? {
        let sql = """
            SELECT value_json
            FROM omp_kv
            WHERE namespace = ? AND key = ?
            LIMIT 1;
            """
        return try executeQuery(
            sql,
            bind: { stmt in
                try bindText(namespace, index: 1, in: stmt)
                try bindText(key, index: 2, in: stmt)
            },
            mapRow: { stmt in
                try columnText(stmt, index: 0, table: "omp_kv", column: "value_json")
            }
        ).first
    }

    public func upsertOmpKV(
        namespace: String,
        key: String,
        valueJSON: String,
        updatedAt: Date = Date()
    ) throws {
        let sql = """
            INSERT INTO omp_kv (namespace, key, value_json, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(namespace, key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at = excluded.updated_at;
            """
        try executeUpdate(sql) { stmt in
            try bindText(namespace, index: 1, in: stmt)
            try bindText(key, index: 2, in: stmt)
            try bindText(valueJSON, index: 3, in: stmt)
            try bindDate(updatedAt, index: 4, in: stmt)
        }
    }

    public func deleteOmpKV(namespace: String, key: String) throws {
        try executeUpdate("DELETE FROM omp_kv WHERE namespace = ? AND key = ?;") { stmt in
            try bindText(namespace, index: 1, in: stmt)
            try bindText(key, index: 2, in: stmt)
        }
    }

    public func loadAllOmpKV(namespace: String) throws -> [String: String] {
        let sql = """
            SELECT key, value_json
            FROM omp_kv
            WHERE namespace = ?
            ORDER BY key ASC;
            """
        let pairs = try executeQuery(
            sql,
            bind: { stmt in try bindText(namespace, index: 1, in: stmt) },
            mapRow: { stmt in
                (
                    key: try columnText(stmt, index: 0, table: "omp_kv", column: "key"),
                    valueJSON: try columnText(stmt, index: 1, table: "omp_kv", column: "value_json")
                )
            }
        )
        var result: [String: String] = [:]
        result.reserveCapacity(pairs.count)
        for pair in pairs {
            result[pair.key] = pair.valueJSON
        }
        return result
    }

    public func loadAllOmpKV() throws -> [String: [String: String]] {
        let sql = """
            SELECT namespace, key, value_json
            FROM omp_kv
            ORDER BY namespace ASC, key ASC;
            """
        let rows = try executeQuery(sql) { stmt in
            (
                namespace: try columnText(stmt, index: 0, table: "omp_kv", column: "namespace"),
                key: try columnText(stmt, index: 1, table: "omp_kv", column: "key"),
                valueJSON: try columnText(stmt, index: 2, table: "omp_kv", column: "value_json")
            )
        }
        var grouped: [String: [String: String]] = [:]
        for row in rows {
            grouped[row.namespace, default: [:]][row.key] = row.valueJSON
        }
        return grouped
    }

    // MARK: - Pragmas & Migrations

    private static func configurePragmas(on handle: OpaquePointer) throws {
        try executeRawSQL("PRAGMA journal_mode=WAL;", on: handle)
        try executeRawSQL("PRAGMA foreign_keys=ON;", on: handle)
        try executeRawSQL("PRAGMA busy_timeout=5000;", on: handle)
    }

    private static func runMigrations(on handle: OpaquePointer) throws {
        try executeRawSQL(
            """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at REAL NOT NULL
            );
            """,
            on: handle
        )

        let currentVersion = try fetchMaxMigrationVersion(on: handle)
        if currentVersion < 1 {
            try executeRawSQL("BEGIN IMMEDIATE;", on: handle)
            do {
                try executeRawSQL(v1SchemaSQL, on: handle)
                try recordMigration(version: 1, on: handle)
                try executeRawSQL("COMMIT;", on: handle)
            } catch {
                try? executeRawSQL("ROLLBACK;", on: handle)
                throw error
            }
        }
        if currentVersion < 2 {
            try executeRawSQL("BEGIN IMMEDIATE;", on: handle)
            do {
                try executeRawSQL(v2SchemaSQL, on: handle)
                try recordMigration(version: 2, on: handle)
                try executeRawSQL("COMMIT;", on: handle)
            } catch {
                try? executeRawSQL("ROLLBACK;", on: handle)
                throw error
            }
        }
    }

    private static func fetchMaxMigrationVersion(on handle: OpaquePointer) throws -> Int {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(
            handle,
            "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;",
            -1,
            &stmt,
            nil
        )
        guard rc == SQLITE_OK, let stmt else {
            throw VibeArborDatabaseError.prepareFailed(code: rc, message: lastErrorMessage(on: handle))
        }
        defer { sqlite3_finalize(stmt) }

        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_ROW else {
            throw VibeArborDatabaseError.stepFailed(code: stepRC, message: lastErrorMessage(on: handle))
        }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private static func recordMigration(version: Int, on handle: OpaquePointer) throws {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(
            handle,
            "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?);",
            -1,
            &stmt,
            nil
        )
        guard rc == SQLITE_OK, let stmt else {
            throw VibeArborDatabaseError.prepareFailed(code: rc, message: lastErrorMessage(on: handle))
        }
        defer { sqlite3_finalize(stmt) }

        let bindVersionRC = sqlite3_bind_int(stmt, 1, Int32(version))
        guard bindVersionRC == SQLITE_OK else {
            throw VibeArborDatabaseError.bindFailed(code: bindVersionRC, message: lastErrorMessage(on: handle))
        }
        let bindDateRC = sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        guard bindDateRC == SQLITE_OK else {
            throw VibeArborDatabaseError.bindFailed(code: bindDateRC, message: lastErrorMessage(on: handle))
        }

        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else {
            throw VibeArborDatabaseError.stepFailed(code: stepRC, message: lastErrorMessage(on: handle))
        }
    }

    private static func executeRawSQL(_ sql: String, on handle: OpaquePointer) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? lastErrorMessage(on: handle)
            if let errMsg {
                sqlite3_free(errMsg)
            }
            throw VibeArborDatabaseError.stepFailed(code: rc, message: message)
        }
    }

    private static func lastErrorMessage(on handle: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(handle))
    }

    private static let v1SchemaSQL = """
        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL,
            root_path TEXT NOT NULL,
            forge_kind TEXT NOT NULL,
            forge_base_url TEXT,
            remote_url TEXT,
            default_branch TEXT NOT NULL,
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS workspaces (
            id TEXT PRIMARY KEY NOT NULL,
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            parent_workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
            name TEXT NOT NULL,
            branch TEXT NOT NULL,
            pr_number INTEGER,
            worktree_path TEXT NOT NULL,
            tags_json TEXT NOT NULL,
            allow_lan_server INTEGER NOT NULL,
            setup_status TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_workspaces_project_id ON workspaces(project_id);

        CREATE TABLE IF NOT EXISTS scene_layouts (
            scene_id TEXT PRIMARY KEY NOT NULL,
            active_workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
            main_tabs_json TEXT NOT NULL,
            sidebar_open INTEGER NOT NULL,
            sidebar_full_screen INTEGER NOT NULL,
            sidebar_tabs_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS agent_sessions (
            id TEXT PRIMARY KEY NOT NULL,
            workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
            mode TEXT NOT NULL,
            provider_id TEXT,
            model_id TEXT,
            state TEXT NOT NULL,
            transcript_path TEXT,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_agent_sessions_workspace_id ON agent_sessions(workspace_id);

        CREATE TABLE IF NOT EXISTS terminals (
            id TEXT PRIMARY KEY NOT NULL,
            workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
            title TEXT NOT NULL,
            cwd TEXT NOT NULL,
            worker_uuid TEXT,
            listening_ports_json TEXT NOT NULL,
            scrollback_path TEXT,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_terminals_workspace_id ON terminals(workspace_id);

        CREATE TABLE IF NOT EXISTS tasks (
            id TEXT PRIMARY KEY NOT NULL,
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
            title TEXT NOT NULL,
            description TEXT NOT NULL,
            status TEXT NOT NULL,
            dependencies_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_tasks_project_id ON tasks(project_id);

        CREATE TABLE IF NOT EXISTS local_pages (
            id TEXT PRIMARY KEY NOT NULL,
            slug TEXT NOT NULL UNIQUE,
            workspace_id TEXT REFERENCES workspaces(id) ON DELETE CASCADE,
            title TEXT NOT NULL,
            directory_path TEXT NOT NULL,
            entry_file TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_local_pages_workspace_id ON local_pages(workspace_id);
        """

    private static let v2SchemaSQL = """
        CREATE TABLE IF NOT EXISTS omp_kv (
            namespace TEXT NOT NULL,
            key TEXT NOT NULL,
            value_json TEXT NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY (namespace, key)
        );
        """

    // MARK: - Statement Helpers

    private func requireHandle() throws -> OpaquePointer {
        guard let db else {
            throw VibeArborDatabaseError.closed
        }
        return db
    }

    private func executeUpdate(_ sql: String, bind: (OpaquePointer) throws -> Void) throws {
        let handle = try requireHandle()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw VibeArborDatabaseError.prepareFailed(code: rc, message: Self.lastErrorMessage(on: handle))
        }
        defer { sqlite3_finalize(stmt) }

        try bind(stmt)

        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else {
            throw VibeArborDatabaseError.stepFailed(code: stepRC, message: Self.lastErrorMessage(on: handle))
        }
    }

    private func executeQuery<T>(
        _ sql: String,
        bind: (OpaquePointer) throws -> Void = { _ in },
        mapRow: (OpaquePointer) throws -> T
    ) throws -> [T] {
        let handle = try requireHandle()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw VibeArborDatabaseError.prepareFailed(code: rc, message: Self.lastErrorMessage(on: handle))
        }
        defer { sqlite3_finalize(stmt) }

        try bind(stmt)

        var results: [T] = []
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                results.append(try mapRow(stmt))
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                throw VibeArborDatabaseError.stepFailed(code: stepRC, message: Self.lastErrorMessage(on: handle))
            }
        }
        return results
    }

    private func bindText(_ value: String, index: Int32, in stmt: OpaquePointer) throws {
        let handle = try requireHandle()
        let rc = value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, sqliteTransient)
        }
        guard rc == SQLITE_OK else {
            throw VibeArborDatabaseError.bindFailed(code: rc, message: Self.lastErrorMessage(on: handle))
        }
    }

    private func bindOptionalText(_ value: String?, index: Int32, in stmt: OpaquePointer) throws {
        if let value {
            try bindText(value, index: index, in: stmt)
        } else {
            let handle = try requireHandle()
            let rc = sqlite3_bind_null(stmt, index)
            guard rc == SQLITE_OK else {
                throw VibeArborDatabaseError.bindFailed(code: rc, message: Self.lastErrorMessage(on: handle))
            }
        }
    }

    private func bindOptionalInt(_ value: Int?, index: Int32, in stmt: OpaquePointer) throws {
        let handle = try requireHandle()
        let rc: Int32
        if let value {
            rc = sqlite3_bind_int64(stmt, index, Int64(value))
        } else {
            rc = sqlite3_bind_null(stmt, index)
        }
        guard rc == SQLITE_OK else {
            throw VibeArborDatabaseError.bindFailed(code: rc, message: Self.lastErrorMessage(on: handle))
        }
    }

    private func bindBool(_ value: Bool, index: Int32, in stmt: OpaquePointer) throws {
        let handle = try requireHandle()
        let rc = sqlite3_bind_int(stmt, index, value ? 1 : 0)
        guard rc == SQLITE_OK else {
            throw VibeArborDatabaseError.bindFailed(code: rc, message: Self.lastErrorMessage(on: handle))
        }
    }

    private func bindDate(_ value: Date, index: Int32, in stmt: OpaquePointer) throws {
        let handle = try requireHandle()
        let rc = sqlite3_bind_double(stmt, index, value.timeIntervalSince1970)
        guard rc == SQLITE_OK else {
            throw VibeArborDatabaseError.bindFailed(code: rc, message: Self.lastErrorMessage(on: handle))
        }
    }

    // MARK: - Row Decoders

    private func columnText(_ stmt: OpaquePointer, index: Int32, table: String, column: String) throws -> String {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            throw VibeArborDatabaseError.corruptRow(table: table, column: column)
        }
        return String(cString: cStr)
    }

    private func columnOptionalText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func columnUUID(_ stmt: OpaquePointer, index: Int32, table: String, column: String) throws -> UUID {
        let raw = try columnText(stmt, index: index, table: table, column: column)
        guard let uuid = UUID(uuidString: raw) else {
            throw VibeArborDatabaseError.corruptRow(table: table, column: column)
        }
        return uuid
    }

    private func columnOptionalUUID(_ stmt: OpaquePointer, index: Int32, table: String, column: String) throws -> UUID? {
        guard let raw = columnOptionalText(stmt, index: index) else {
            return nil
        }
        guard let uuid = UUID(uuidString: raw) else {
            throw VibeArborDatabaseError.corruptRow(table: table, column: column)
        }
        return uuid
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else {
            return nil
        }
        return Int(sqlite3_column_int64(stmt, index))
    }

    private func columnBool(_ stmt: OpaquePointer, index: Int32) -> Bool {
        sqlite3_column_int(stmt, index) != 0
    }

    private func columnDate(_ stmt: OpaquePointer, index: Int32) -> Date {
        Date(timeIntervalSince1970: sqlite3_column_double(stmt, index))
    }

    private func decodeProject(from stmt: OpaquePointer) throws -> ProjectRecord {
        ProjectRecord(
            id: try columnUUID(stmt, index: 0, table: "projects", column: "id"),
            name: try columnText(stmt, index: 1, table: "projects", column: "name"),
            rootPath: try columnText(stmt, index: 2, table: "projects", column: "root_path"),
            forgeKind: try columnText(stmt, index: 3, table: "projects", column: "forge_kind"),
            forgeBaseURL: columnOptionalText(stmt, index: 4),
            remoteURL: columnOptionalText(stmt, index: 5),
            defaultBranch: try columnText(stmt, index: 6, table: "projects", column: "default_branch"),
            createdAt: columnDate(stmt, index: 7)
        )
    }

    private func decodeWorkspace(from stmt: OpaquePointer) throws -> WorkspaceRecord {
        WorkspaceRecord(
            id: try columnUUID(stmt, index: 0, table: "workspaces", column: "id"),
            projectID: try columnUUID(stmt, index: 1, table: "workspaces", column: "project_id"),
            parentWorkspaceID: try columnOptionalUUID(stmt, index: 2, table: "workspaces", column: "parent_workspace_id"),
            name: try columnText(stmt, index: 3, table: "workspaces", column: "name"),
            branch: try columnText(stmt, index: 4, table: "workspaces", column: "branch"),
            prNumber: columnOptionalInt(stmt, index: 5),
            worktreePath: try columnText(stmt, index: 6, table: "workspaces", column: "worktree_path"),
            tagsJSON: try columnText(stmt, index: 7, table: "workspaces", column: "tags_json"),
            allowLANServer: columnBool(stmt, index: 8),
            setupStatus: try columnText(stmt, index: 9, table: "workspaces", column: "setup_status"),
            createdAt: columnDate(stmt, index: 10)
        )
    }

    private func decodeSceneLayout(from stmt: OpaquePointer) throws -> SceneLayoutRecord {
        SceneLayoutRecord(
            sceneID: try columnText(stmt, index: 0, table: "scene_layouts", column: "scene_id"),
            activeWorkspaceID: try columnOptionalUUID(stmt, index: 1, table: "scene_layouts", column: "active_workspace_id"),
            mainTabsJSON: try columnText(stmt, index: 2, table: "scene_layouts", column: "main_tabs_json"),
            sidebarOpen: columnBool(stmt, index: 3),
            sidebarFullScreen: columnBool(stmt, index: 4),
            sidebarTabsJSON: try columnText(stmt, index: 5, table: "scene_layouts", column: "sidebar_tabs_json"),
            updatedAt: columnDate(stmt, index: 6)
        )
    }

    private func decodeAgentSession(from stmt: OpaquePointer) throws -> AgentSessionRecord {
        AgentSessionRecord(
            id: try columnUUID(stmt, index: 0, table: "agent_sessions", column: "id"),
            workspaceID: try columnUUID(stmt, index: 1, table: "agent_sessions", column: "workspace_id"),
            mode: try columnText(stmt, index: 2, table: "agent_sessions", column: "mode"),
            providerID: try columnOptionalUUID(stmt, index: 3, table: "agent_sessions", column: "provider_id"),
            modelID: columnOptionalText(stmt, index: 4),
            state: try columnText(stmt, index: 5, table: "agent_sessions", column: "state"),
            transcriptPath: columnOptionalText(stmt, index: 6),
            updatedAt: columnDate(stmt, index: 7)
        )
    }

    private func decodeTerminal(from stmt: OpaquePointer) throws -> TerminalRecord {
        TerminalRecord(
            id: try columnUUID(stmt, index: 0, table: "terminals", column: "id"),
            workspaceID: try columnUUID(stmt, index: 1, table: "terminals", column: "workspace_id"),
            title: try columnText(stmt, index: 2, table: "terminals", column: "title"),
            cwd: try columnText(stmt, index: 3, table: "terminals", column: "cwd"),
            workerUUID: columnOptionalText(stmt, index: 4),
            listeningPortsJSON: try columnText(stmt, index: 5, table: "terminals", column: "listening_ports_json"),
            scrollbackPath: columnOptionalText(stmt, index: 6),
            createdAt: columnDate(stmt, index: 7)
        )
    }

    private func decodeTask(from stmt: OpaquePointer) throws -> TaskRecord {
        let statusRaw = try columnText(stmt, index: 5, table: "tasks", column: "status")
        guard let status = TaskStatus(rawValue: statusRaw) else {
            throw VibeArborDatabaseError.corruptRow(table: "tasks", column: "status")
        }
        return TaskRecord(
            id: try columnUUID(stmt, index: 0, table: "tasks", column: "id"),
            projectID: try columnUUID(stmt, index: 1, table: "tasks", column: "project_id"),
            workspaceID: try columnOptionalUUID(stmt, index: 2, table: "tasks", column: "workspace_id"),
            title: try columnText(stmt, index: 3, table: "tasks", column: "title"),
            description: try columnText(stmt, index: 4, table: "tasks", column: "description"),
            status: status,
            dependenciesJSON: try columnText(stmt, index: 6, table: "tasks", column: "dependencies_json"),
            updatedAt: columnDate(stmt, index: 7)
        )
    }

    private func decodeLocalPage(from stmt: OpaquePointer) throws -> LocalPageRecord {
        LocalPageRecord(
            id: try columnUUID(stmt, index: 0, table: "local_pages", column: "id"),
            slug: try columnText(stmt, index: 1, table: "local_pages", column: "slug"),
            workspaceID: try columnOptionalUUID(stmt, index: 2, table: "local_pages", column: "workspace_id"),
            title: try columnText(stmt, index: 3, table: "local_pages", column: "title"),
            directoryPath: try columnText(stmt, index: 4, table: "local_pages", column: "directory_path"),
            entryFile: try columnText(stmt, index: 5, table: "local_pages", column: "entry_file"),
            createdAt: columnDate(stmt, index: 6)
        )
    }
}
