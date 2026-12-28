import Darwin
import ExtensionFoundation
import Foundation
import os
import VibeArborContracts
import VibeArborOmpFFI

@main
struct AgentRuntimeWorkerExtension: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "app.vibearbor.ios", name: "agent-worker")
    }

    private let service = AgentWorkerXPCService()

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { [service] connection in
            connection.exportedInterface = makeAgentWorkerXPCInterface()
            connection.exportedObject = service
            connection.resume()
            return true
        }
    }
}

private struct AgentSessionRecord {
    let sessionID: String
    let worktreePath: String
    let mode: String
    let providerConfigJSON: String
    let hasAPIKey: Bool
    var state: AgentSessionState
    var initialized: Bool
    var steeredPrompts: [String]
}

/// Out-of-process XPC service hosting ACP session orchestration and `VibeArborOmpFFI` tools.
final class AgentWorkerXPCService: NSObject, AgentWorkerXPCProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: AgentSessionRecord] = [:]

    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void) {
        let version = String(cString: vibearbor_omp_natives_version())
        let availableMemory = UInt64(os_proc_available_memory())
        let pid = getpid()
        reply(version, availableMemory, pid)
    }

    func startSession(
        sessionID: String,
        worktreePath: String,
        mode: String,
        providerConfigJSON: String,
        apiKey: String,
        reply: @escaping @Sendable (Bool, String?) -> Void
    ) {
        let trimmedID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            reply(false, "Session ID must not be empty.")
            return
        }

        var isDir: ObjCBool = false
        guard !worktreePath.isEmpty,
              FileManager.default.fileExists(atPath: worktreePath, isDirectory: &isDir),
              isDir.boolValue
        else {
            reply(false, "Worktree path does not exist or is not a directory: \(worktreePath)")
            return
        }

        let record = AgentSessionRecord(
            sessionID: trimmedID,
            worktreePath: worktreePath,
            mode: mode,
            providerConfigJSON: providerConfigJSON,
            hasAPIKey: !apiKey.isEmpty,
            state: .idle,
            initialized: false,
            steeredPrompts: []
        )

        lock.lock()
        sessions[trimmedID] = record
        lock.unlock()

        reply(true, nil)
    }

    func sendACPFrame(
        sessionID: String,
        frameJSON: String,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        guard let requestData = frameJSON.data(using: .utf8),
              let rawObject = try? JSONSerialization.jsonObject(with: requestData) as? [String: Any]
        else {
            let errFrame = Self.jsonRPCError(id: nil, code: -32700, message: "Parse error: invalid JSON-RPC frame")
            reply(2, errFrame, "Invalid JSON-RPC frame\n")
            return
        }

        let requestID = rawObject["id"]
        guard let method = rawObject["method"] as? String, !method.isEmpty else {
            let errFrame = Self.jsonRPCError(id: requestID, code: -32600, message: "Invalid Request: missing 'method'")
            reply(2, errFrame, "Missing JSON-RPC 'method'\n")
            return
        }

        let params: [String: Any] = {
            if let dict = rawObject["params"] as? [String: Any] {
                return dict
            }
            if let paramsJSON = rawObject["paramsJSON"] as? String,
               let data = paramsJSON.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
                return parsed
            }
            return [:]
        }()

        enum SessionDispatch {
            case missing
            case cancelled
            case response(Int32, String, String)
            case toolCall(worktreePath: String)
        }

        let dispatch: SessionDispatch = lock.withLock {
            guard var session = sessions[sessionID] else {
                return .missing
            }

            if session.state == .cancelled && method != "session/new" {
                return .cancelled
            }

            switch method {
            case "initialize":
                session.initialized = true
                session.state = .idle
                sessions[sessionID] = session

                let version = String(cString: vibearbor_omp_natives_version())
                let result: [String: Any] = [
                    "protocolVersion": "2025-03-26",
                    "agentInfo": [
                        "name": "vibearbor-omp-agent",
                        "version": version,
                    ],
                    "capabilities": [
                        "hashlineEdit": true,
                        "workspaceSearch": true,
                        "steering": true,
                    ],
                ]
                return .response(0, Self.jsonRPCResult(id: requestID, result: result), "")

            case "session/new":
                session.state = .idle
                session.initialized = true
                session.steeredPrompts.removeAll()
                sessions[sessionID] = session

                let result: [String: Any] = [
                    "sessionId": session.sessionID,
                    "worktreePath": session.worktreePath,
                    "mode": session.mode,
                    "state": session.state.rawValue,
                    "hasAPIKey": session.hasAPIKey,
                ]
                return .response(0, Self.jsonRPCResult(id: requestID, result: result), "")

            case "session/cancel":
                session.state = .cancelled
                sessions[sessionID] = session
                return .response(
                    0,
                    Self.jsonRPCResult(id: requestID, result: ["cancelled": true, "sessionId": sessionID]),
                    ""
                )

            case "session/steer":
                let instruction = (params["instruction"] as? String)
                    ?? (params["message"] as? String)
                    ?? ""
                guard !instruction.isEmpty else {
                    let errFrame = Self.jsonRPCError(
                        id: requestID,
                        code: -32602,
                        message: "Invalid params: 'instruction' is required for session/steer"
                    )
                    return .response(2, errFrame, "Missing steer instruction\n")
                }
                session.steeredPrompts.append(instruction)
                let count = session.steeredPrompts.count
                sessions[sessionID] = session
                return .response(
                    0,
                    Self.jsonRPCResult(id: requestID, result: ["steered": true, "queuedCount": count]),
                    ""
                )

            case "tools/hashline_read", "tools/hashline_apply", "tools/search":
                return .toolCall(worktreePath: session.worktreePath)

            default:
                let errFrame = Self.jsonRPCError(
                    id: requestID,
                    code: -32601,
                    message: "Method not found: \(method)"
                )
                return .response(127, errFrame, "Method not found: \(method)\n")
            }
        }

        switch dispatch {
        case .missing:
            let errFrame = Self.jsonRPCError(
                id: requestID,
                code: -32004,
                message: "Unknown agent session: \(sessionID)"
            )
            reply(1, errFrame, "Unknown agent session: \(sessionID)\n")

        case .cancelled:
            let errFrame = Self.jsonRPCError(
                id: requestID,
                code: -32005,
                message: "Session '\(sessionID)' has been cancelled"
            )
            reply(1, errFrame, "Session cancelled\n")

        case .response(let code, let frame, let stderr):
            reply(code, frame, stderr)

        case .toolCall(let worktreePath):
            switch method {
            case "tools/hashline_read":
                let relPath = (params["relativePath"] as? String) ?? (params["path"] as? String) ?? ""
                let startLine = (params["startLine"] as? Int32) ?? (params["start_line"] as? Int32) ?? 0
                let endLine = (params["endLine"] as? Int32) ?? (params["end_line"] as? Int32) ?? 0

                let (code, stdout, stderr) = Self.callHashlineRead(
                    worktreePath: worktreePath,
                    relativePath: relPath,
                    startLine: startLine,
                    endLine: endLine
                )
                if code == 0 {
                    reply(0, Self.jsonRPCResult(id: requestID, result: ["content": stdout, "relativePath": relPath]), "")
                } else {
                    let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    reply(code, Self.jsonRPCError(id: requestID, code: -32010, message: msg.isEmpty ? "hashline_read failed" : msg), stderr)
                }

            case "tools/hashline_apply":
                let relPath = (params["relativePath"] as? String) ?? (params["path"] as? String) ?? ""
                let editsJSON: String = {
                    if let s = (params["editsJSON"] as? String) ?? (params["edits_json"] as? String) {
                        return s
                    }
                    if let arr = params["edits"],
                       let data = try? JSONSerialization.data(withJSONObject: arr),
                       let str = String(data: data, encoding: .utf8)
                    {
                        return str
                    }
                    return ""
                }()

                let (code, stdout, stderr) = Self.callHashlineApply(
                    worktreePath: worktreePath,
                    relativePath: relPath,
                    editsJSON: editsJSON
                )
                if code == 0 {
                    reply(0, Self.jsonRPCResult(id: requestID, result: ["diff": stdout, "relativePath": relPath]), "")
                } else {
                    let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    reply(code, Self.jsonRPCError(id: requestID, code: -32011, message: msg.isEmpty ? "hashline_apply failed" : msg), stderr)
                }

            case "tools/search":
                let query = (params["query"] as? String) ?? ""
                let isRegex = (params["isRegex"] as? Bool) ?? (params["is_regex"] as? Bool) ?? false
                let maxResults = (params["maxResults"] as? Int32) ?? (params["max_results"] as? Int32) ?? 100

                let (code, stdout, stderr) = Self.callWorkspaceSearch(
                    worktreePath: worktreePath,
                    query: query,
                    isRegex: isRegex,
                    maxResults: maxResults
                )
                if code == 0 {
                    let matchesObject: Any = {
                        if let data = stdout.data(using: .utf8),
                           let parsed = try? JSONSerialization.jsonObject(with: data)
                        {
                            return parsed
                        }
                        return []
                    }()
                    reply(0, Self.jsonRPCResult(id: requestID, result: ["matches": matchesObject]), "")
                } else {
                    let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    reply(code, Self.jsonRPCError(id: requestID, code: -32012, message: msg.isEmpty ? "search failed" : msg), stderr)
                }

            default:
                break
            }
        }
    }

    func hashLineReadFile(
        worktreePath: String,
        relativePath: String,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        let (code, stdout, stderr) = Self.callHashlineRead(
            worktreePath: worktreePath,
            relativePath: relativePath,
            startLine: 0,
            endLine: 0
        )
        reply(code, stdout, stderr)
    }

    func hashLineApplyEdit(
        worktreePath: String,
        relativePath: String,
        editsJSON: String,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        let (code, stdout, stderr) = Self.callHashlineApply(
            worktreePath: worktreePath,
            relativePath: relativePath,
            editsJSON: editsJSON
        )
        reply(code, stdout, stderr)
    }

    func cancelSession(sessionID: String, reply: @escaping @Sendable () -> Void) {
        lock.lock()
        if var session = sessions[sessionID] {
            session.state = .cancelled
            sessions[sessionID] = session
        }
        lock.unlock()
        reply()
    }

    // MARK: - FFI Helpers

    private static func callHashlineRead(
        worktreePath: String,
        relativePath: String,
        startLine: Int32,
        endLine: Int32
    ) -> (Int32, String, String) {
        let result = worktreePath.withCString { rootPtr in
            relativePath.withCString { relPtr in
                vibearbor_omp_hashline_read(rootPtr, relPtr, startLine, endLine)
            }
        }
        return unpackAndFree(result)
    }

    private static func callHashlineApply(
        worktreePath: String,
        relativePath: String,
        editsJSON: String
    ) -> (Int32, String, String) {
        let result = worktreePath.withCString { rootPtr in
            relativePath.withCString { relPtr in
                editsJSON.withCString { editsPtr in
                    vibearbor_omp_hashline_apply(rootPtr, relPtr, editsPtr)
                }
            }
        }
        return unpackAndFree(result)
    }

    private static func callWorkspaceSearch(
        worktreePath: String,
        query: String,
        isRegex: Bool,
        maxResults: Int32
    ) -> (Int32, String, String) {
        let result = worktreePath.withCString { rootPtr in
            query.withCString { queryPtr in
                vibearbor_omp_workspace_search(rootPtr, queryPtr, isRegex ? 1 : 0, maxResults)
            }
        }
        return unpackAndFree(result)
    }

    private static func unpackAndFree(_ result: VibeArborOmpResult) -> (Int32, String, String) {
        defer {
            vibearbor_omp_result_free(result)
        }
        let stdout = result.stdout_utf8.map { String(cString: $0) } ?? ""
        let stderr = result.stderr_utf8.map { String(cString: $0) } ?? ""
        return (result.exit_code, stdout, stderr)
    }

    // MARK: - JSON-RPC 2.0 Helpers

    private static func jsonRPCResult(id: Any?, result: Any) -> String {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "result": result,
        ]
        payload["id"] = id ?? NSNull()
        return encodeJSON(payload)
    }

    private static func jsonRPCError(id: Any?, code: Int, message: String) -> String {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "error": [
                "code": code,
                "message": message,
            ],
        ]
        payload["id"] = id ?? NSNull()
        return encodeJSON(payload)
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else {
            return #"{"jsonrpc":"2.0","error":{"code":-32603,"message":"Internal JSON encoding error"}}"#
        }
        return text
    }
}
