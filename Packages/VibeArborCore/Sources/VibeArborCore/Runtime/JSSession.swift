import Darwin
import Foundation
import JavaScriptCore
import SQLite3
import VibeArborContracts

// MARK: - Sandbox Policy

public enum SandboxError: Error, LocalizedError, Sendable, Equatable {
    case protectedDatabasePath(String)
    case outsideSandbox(String)

    public var errorDescription: String? {
        switch self {
        case let .protectedDatabasePath(path):
            return "sandbox error: access to protected database path '\(path)' is denied"
        case let .outsideSandbox(path):
            return "sandbox error: path '\(path)' escapes sandbox root"
        }
    }
}

public struct SandboxPolicy: Sendable {
    public let resolvedRoot: String

    public init(sandboxRoot: String) {
        self.resolvedRoot = (try? Self.normalize(sandboxRoot)) ?? "/"
    }

    public func resolvePath(_ path: String, relativeTo cwd: String) -> Result<String, SandboxError> {
        let candidate: String
        if (path as NSString).isAbsolutePath {
            candidate = path
        } else {
            candidate = (cwd as NSString).appendingPathComponent(path)
        }
        guard let normalized = try? Self.normalize(candidate) else {
            return .failure(.outsideSandbox(path))
        }

        let lowercased = normalized.lowercased()
        if lowercased == "/vibearborinternal.noindex/db"
            || lowercased.contains("/vibearborinternal.noindex/db/")
            || lowercased.hasSuffix("/vibearborinternal.noindex/db")
        {
            return .failure(.protectedDatabasePath(path))
        }

        if normalized != resolvedRoot && !normalized.hasPrefix(resolvedRoot + "/") {
            return .failure(.outsideSandbox(path))
        }

        return .success(normalized)
    }

    /// Resolves a Vercel-style `/api/...` route strictly inside `<rootPath>/api`, enforcing
    /// symlink containment via `SandboxPolicy`, rejecting dotfile segments on both raw/decoded
    /// and canonicalized paths, and rejecting `.env`, `.env.*`, `.git`, and `VibeArborInternal.noindex/db/`.
    public static func resolveConfinedAPIFile(for urlPath: String, rootPath: String) -> String? {
        guard !urlPath.isEmpty,
              !urlPath.contains("\0"),
              !urlPath.contains("\\"),
              !TailwindCompilerHost.containsDeniedPathPattern(urlPath)
        else {
            return nil
        }
        if let decodedURL = urlPath.removingPercentEncoding {
            guard !decodedURL.contains("\0"),
                  !decodedURL.contains("\\"),
                  !TailwindCompilerHost.containsDeniedPathPattern(decodedURL)
            else {
                return nil
            }
        }

        let rootPolicy = SandboxPolicy(sandboxRoot: rootPath)
        guard case let .success(apiRoot) = rootPolicy.resolvePath("api", relativeTo: rootPath),
              !TailwindCompilerHost.containsDeniedPathPattern(apiRoot)
        else {
            return nil
        }

        var isAPIDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: apiRoot, isDirectory: &isAPIDir), isAPIDir.boolValue else {
            return nil
        }

        var trimmed = urlPath
        if trimmed == "/api" {
            trimmed = "index"
        } else if trimmed.hasPrefix("/api/") {
            trimmed = String(trimmed.dropFirst("/api/".count))
        } else {
            return nil
        }

        while trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        if trimmed.isEmpty {
            trimmed = "index"
        }

        let rawSegments = trimmed.split(separator: "/").map(String.init)
        guard !rawSegments.isEmpty,
              !rawSegments.contains(where: { $0.hasPrefix(".") })
        else {
            return nil
        }
        if let decodedTrimmed = trimmed.removingPercentEncoding {
            let decodedSegments = decodedTrimmed.split(separator: "/").map(String.init)
            guard !decodedSegments.contains(where: { $0.hasPrefix(".") }) else {
                return nil
            }
        }

        let baseRel = rawSegments.joined(separator: "/")
        let extensions = ["ts", "js", "mts", "mjs", "cjs"]
        var candidates: [String] = []
        let lastSeg = rawSegments.last ?? ""
        if lastSeg.contains(".") {
            candidates.append(baseRel)
        } else {
            for ext in extensions {
                candidates.append("\(baseRel).\(ext)")
            }
            for ext in extensions {
                candidates.append("\(baseRel)/index.\(ext)")
            }
        }

        let apiPolicy = SandboxPolicy(sandboxRoot: apiRoot)
        for rel in candidates {
            guard !TailwindCompilerHost.containsDeniedPathPattern(rel),
                  case let .success(canonical) = apiPolicy.resolvePath(rel, relativeTo: apiRoot),
                  !TailwindCompilerHost.containsDeniedPathPattern(canonical)
            else {
                continue
            }

            let canonicalRel: String
            if canonical == apiRoot {
                canonicalRel = ""
            } else if canonical.hasPrefix(apiRoot + "/") {
                canonicalRel = String(canonical.dropFirst(apiRoot.count + 1))
            } else {
                continue
            }
            let canonicalSegments = canonicalRel.split(separator: "/").map(String.init)
            guard !canonicalSegments.isEmpty,
                  !canonicalSegments.contains(where: { $0.hasPrefix(".") })
            else {
                continue
            }

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: canonical, isDirectory: &isDir), !isDir.boolValue {
                return canonical
            }
        }
        return nil
    }

    /// Walks path components left-to-right from root, resolving every existing symlink prefix
    /// before interpreting `..` or appending non-existent leaf components.
    public static func normalize(_ rawPath: String) throws -> String {
        var queue = rawPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        var resolvedPrefix: [String] = []
        var missingTail: [String] = []
        var symlinkHops = 0

        while !queue.isEmpty {
            let component = queue.removeFirst()
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !missingTail.isEmpty {
                    missingTail.removeLast()
                } else if !resolvedPrefix.isEmpty {
                    resolvedPrefix.removeLast()
                }
                continue
            }

            if !missingTail.isEmpty {
                missingTail.append(component)
                continue
            }

            let candidate = "/" + (resolvedPrefix + [component]).joined(separator: "/")
            var st = stat()
            if lstat(candidate, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    symlinkHops += 1
                    if symlinkHops > 40 {
                        throw SandboxError.outsideSandbox(rawPath)
                    }
                    guard let linkTarget = readSymlinkTarget(at: candidate) else {
                        throw SandboxError.outsideSandbox(rawPath)
                    }
                    let targetComponents = linkTarget
                        .split(separator: "/", omittingEmptySubsequences: true)
                        .map(String.init)
                    if linkTarget.hasPrefix("/") {
                        resolvedPrefix.removeAll()
                    }
                    queue = targetComponents + queue
                } else {
                    resolvedPrefix.append(component)
                }
            } else if errno == ENOENT {
                missingTail.append(component)
            } else {
                throw SandboxError.outsideSandbox(rawPath)
            }
        }

        let allComponents = resolvedPrefix + missingTail
        return allComponents.isEmpty ? "/" : "/" + allComponents.joined(separator: "/")
    }

    private static func readSymlinkTarget(at path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = readlink(path, &buffer, Int(PATH_MAX))
        guard len >= 0 else { return nil }
        buffer[len] = 0
        let bytes = buffer.prefix(len).map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}

// MARK: - SQLite3 Handle

final class SQLiteHandle {
    var db: OpaquePointer?

    init(db: OpaquePointer?) {
        self.db = db
    }

    func close() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    deinit {
        close()
    }
}

// MARK: - Bun.serve Hook Contract

/// Registration descriptor passed to `JSSession.onServeRequest` when JS calls `Bun.serve(options)`.
public struct BunServeRegistration: Sendable {
    public let port: UInt16
    public let hostname: String

    public init(port: UInt16, hostname: String) {
        self.port = port
        self.hostname = hostname
    }
}

// MARK: - JS Session

final class JSSession: @unchecked Sendable {
    static let processExitSentinelPrefix = "__VA_PROCESS_EXIT__:"

    let eventLoop: JSEventLoop
    private(set) var context: JSContext!
    var cwd: String
    let argv: [String]
    var env: [String: String]
    let sandbox: SandboxPolicy
    let urlSession: URLSession
    let moduleCompiler: any JSModuleCompiling
    let onServeRequest: (@Sendable (BunServeRegistration) -> String?)?

    private var _stdout: String = ""
    private var _stderr: String = ""
    private var _lastError: String?
    private var _exitCode: Int32?

    var lastError: String? {
        get { outputLock.withLock { _lastError } }
        set { outputLock.withLock { _lastError = newValue } }
    }

    var exitCode: Int32? {
        get { outputLock.withLock { _exitCode } }
        set { outputLock.withLock { _exitCode = newValue } }
    }

    var databases: [Int: SQLiteHandle] = [:]
    var nextDBID: Int = 1
    var serveHandlers: [Int: JSValue] = [:]
    var nextServeID: Int = 1

    var moduleLoader: ModuleLoader?
    var testRunnerBridge: TestRunner?

    private let outputLock = NSLock()
    private var closed = false

    init?(
        cwd: String,
        argv: [String] = ["bun"],
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling,
        cancelFlag: JSCancelFlag = JSCancelFlag(),
        onServeRequest: (@Sendable (BunServeRegistration) -> String?)? = nil
    ) {
        self.cwd = (try? SandboxPolicy.normalize(cwd)) ?? cwd
        self.argv = argv
        self.env = env
        self.sandbox = sandbox
        self.urlSession = urlSession
        self.moduleCompiler = moduleCompiler
        self.onServeRequest = onServeRequest
        self.eventLoop = JSEventLoop(urlSession: urlSession, cancelFlag: cancelFlag)

        let created: Bool = eventLoop.performSync {
            autoreleasepool {
                guard let ctx = JSContext() else {
                    return false
                }
                self.context = ctx
                self.installCoreBindings()
                self.eventLoop.installGlobals(on: ctx, session: self)
                NodeBuiltins.install(on: ctx, session: self)
                return true
            }
        } ?? false

        if !created {
            outputLock.withLock {
                closed = true
            }
            eventLoop.stop()
            return nil
        }

        eventLoop.performSync {
            autoreleasepool {
                let loader = ModuleLoader(session: self, compiler: self.moduleCompiler)
                self.moduleLoader = loader
                loader.installRequireGlobal(on: self.context)
            }
        }
    }

    deinit {
        closeAll()
    }

    func appendStdout(_ line: String) {
        outputLock.withLock {
            _stdout += line
        }
    }

    func appendStderr(_ line: String) {
        outputLock.withLock {
            _stderr += line
        }
    }

    func snapshotOutput() -> (stdout: String, stderr: String) {
        outputLock.withLock { (_stdout, _stderr) }
    }

    func evaluateScript(_ source: String, sourceURL: URL? = nil) -> JSValue? {
        eventLoop.performSync {
            autoreleasepool {
                guard let ctx = self.context else { return nil }
                if let sourceURL {
                    return ctx.evaluateScript(source, withSourceURL: sourceURL)
                }
                return ctx.evaluateScript(source)
            }
        } ?? nil
    }

    func drainUntilIdle(
        timeout: TimeInterval,
        cancelCheck: (@Sendable () -> Bool)? = nil
    ) -> JSEventLoopDrainOutcome {
        eventLoop.drainUntilIdle(timeout: timeout, cancelCheck: cancelCheck)
    }

    func throwJS(_ message: String) {
        guard let ctx = context else { return }
        ctx.exception = JSValue(newErrorFromMessage: message, in: ctx)
    }

    func closeAll() {
        let shouldClose: Bool = outputLock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }

        eventLoop.performSync {
            autoreleasepool {
                for handle in self.databases.values {
                    handle.close()
                }
                self.databases.removeAll()
                self.serveHandlers.removeAll()
                self.moduleLoader?.clearCache()
                self.moduleLoader = nil
                self.testRunnerBridge = nil
                self.context?.exceptionHandler = nil
                self.context = nil
            }
        }
        eventLoop.stop()
    }

    private func installCoreBindings() {
        context.exceptionHandler = { [weak self] _, exception in
            guard let self else { return }
            let msg = exception?.toString() ?? "Unknown JavaScript exception"
            if msg.contains(Self.processExitSentinelPrefix) {
                self.outputLock.withLock {
                    if self._exitCode == nil,
                       let range = msg.range(of: Self.processExitSentinelPrefix),
                       let code = Int32(msg[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
                    {
                        self._exitCode = code
                    }
                }
                return
            }
            if let stack = exception?.objectForKeyedSubscript("stack")?.toString(),
               !stack.isEmpty,
               stack != "undefined"
            {
                let line = exception?.objectForKeyedSubscript("line")?.toInt32() ?? 0
                if line > 0 && !msg.contains("line \(line)") {
                    self.lastError = "\(msg) (line \(line))\n\(stack)"
                } else {
                    self.lastError = msg
                }
            } else {
                let line = exception?.objectForKeyedSubscript("line")?.toInt32() ?? 0
                self.lastError = line > 0 ? "\(msg) (line \(line))" : msg
            }
        }

        let logStdout: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStdout(text + "\n")
        }
        let logStderr: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStderr(text + "\n")
        }
        let rawWriteStdout: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStdout(text)
        }
        let rawWriteStderr: @convention(block) (String) -> Void = { [weak self] text in
            self?.appendStderr(text)
        }

        context.setObject(logStdout, forKeyedSubscript: "__vaStdout" as NSString)
        context.setObject(logStderr, forKeyedSubscript: "__vaStderr" as NSString)
        context.setObject(rawWriteStdout, forKeyedSubscript: "__vaRawStdout" as NSString)
        context.setObject(rawWriteStderr, forKeyedSubscript: "__vaRawStderr" as NSString)
        context.setObject(env, forKeyedSubscript: "__vaEnv" as NSString)
        context.setObject(cwd, forKeyedSubscript: "__vaCwd" as NSString)
        context.setObject(argv, forKeyedSubscript: "__vaArgv" as NSString)
        context.setObject(VibeArborJSRuntime.runtimeVersion, forKeyedSubscript: "__vaVersion" as NSString)
        context.setObject(sandbox.resolvedRoot, forKeyedSubscript: "__vaSandboxRoot" as NSString)
        context.setObject(Int(getpid()), forKeyedSubscript: "__vaPid" as NSString)
    }
}
