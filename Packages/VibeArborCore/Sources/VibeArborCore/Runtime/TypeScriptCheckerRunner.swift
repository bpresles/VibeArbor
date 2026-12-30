import CryptoKit
import Darwin
import Foundation
import JavaScriptCore
#if os(iOS) && canImport(os)
import os
#endif

/// Lazily executes a workspace's own `node_modules/typescript/lib/typescript.js` inside a
/// disposable `JSContext` wrapped in `autoreleasepool` for real `tsc -b --noEmit` / `tsc -p <tsconfig> --noEmit` diagnostics.
public enum TypeScriptCheckerRunner: Sendable {
    /// Minimum available process memory (700 MiB) required on iOS before loading `typescript.js` (~9 MiB + AST heap).
    public static let minimumAvailableMemoryBytes: UInt64 = 700 * 1024 * 1024

    public static func defaultAvailableMemoryBytes() -> UInt64? {
        #if os(iOS) && canImport(os)
        let bytes = UInt64(os_proc_available_memory())
        #if targetEnvironment(simulator)
        // iOS Simulator returns 0 when Jetsam memorystatus is not virtualized.
        return bytes > 0 ? bytes : nil
        #else
        return bytes
        #endif
        #else
        // `os_proc_available_memory()` is API_UNAVAILABLE on macOS; host tests allow execution unless explicitly injected.
        return nil
        #endif
    }

    /// Walks upward from `cwd` within `sandbox.resolvedRoot` looking for `node_modules/typescript/lib/typescript.js`.
    public static func findTypeScriptLibrary(from cwd: String, sandbox: SandboxPolicy) -> String? {
        guard case let .success(safeStart) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return nil
        }

        let fm = FileManager.default
        var current = safeStart
        while true {
            let candidate = (current as NSString).appendingPathComponent("node_modules/typescript/lib/typescript.js")
            if case let .success(resolved) = sandbox.resolvePath(candidate, relativeTo: current) {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue {
                    return resolved
                }
            }
            if current == sandbox.resolvedRoot || current == "/" {
                break
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty {
                break
            }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") {
                break
            }
            current = parent
        }
        return nil
    }

    /// Runs `tsc` using the project's `node_modules/typescript/lib/typescript.js`.
    public static func run(
        args: [String],
        cwd: String,
        env: [String: String] = [:],
        sandbox: SandboxPolicy,
        availableMemoryBytes: UInt64? = Self.defaultAvailableMemoryBytes()
    ) -> JSExecutionResult {
        if let available = availableMemoryBytes, available < minimumAvailableMemoryBytes {
            let availableMiB = Double(available) / (1024.0 * 1024.0)
            let warning = String(
                format: "tsc refused: %.0f MiB available memory is below the 700 MiB safety threshold for TypeScript compiler execution. Run 'bun check <file>' for instant Rust oxc_parser syntax checking.\n",
                availableMiB
            )
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: warning)
        }

        if args.contains("--watch") || args.contains("-w") {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "tsc --watch is not supported in one-shot iPadOS execution; run 'tsc --noEmit' or use VibeArbor editor diagnostics.\n"
            )
        }

        guard case let .success(safeCwd) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "sandbox error: cwd '\(cwd)' escapes sandbox root\n")
        }

        BunShimResolver.upgradeInstalledShimDeclarations(from: safeCwd, sandbox: sandbox)

        guard let tsLibPath = findTypeScriptLibrary(from: safeCwd, sandbox: sandbox) else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "error: node_modules/typescript/lib/typescript.js not found under '\(safeCwd)'. Install 'typescript' or run 'bun check <file>' for instant Rust oxc_parser syntax checking.\n"
            )
        }

        guard let tsSource = try? String(contentsOfFile: tsLibPath, encoding: .utf8) else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "error: failed to read '\(tsLibPath)'\n"
            )
        }

        return autoreleasepool {
            executeInDisposableContext(
                tsSource: tsSource,
                tsLibPath: tsLibPath,
                args: args,
                cwd: safeCwd,
                env: env,
                sandbox: sandbox
            )
        }
    }

    // MARK: - Disposable JSContext Host

    private static func executeInDisposableContext(
        tsSource: String,
        tsLibPath: String,
        args: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy
    ) -> JSExecutionResult {
        var maybeCtx: JSContext? = JSContext()
        guard maybeCtx != nil else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create disposable JSContext for tsc\n")
        }
        let injectedGlobalKeys = [
            "__vaTscStdout",
            "__vaTscStderr",
            "__vaTscExit",
            "__vaTscExists",
            "__vaTscCheckPath",
            "__vaTscReadFile",
            "__vaTscReadFileBytes",
            "__vaTscWriteFile",
            "__vaTscWriteFileBase64",
            "__vaTscMkdir",
            "__vaTscUnlink",
            "__vaTscRm",
            "__vaTscRmdir",
            "__vaTscRename",
            "__vaTscCopyFile",
            "__vaTscStat",
            "__vaTscReaddir",
            "__vaTscRealpath",
            "__vaTscUtimes",
            "__vaTscSha256",
            "__vaTscCwd",
            "__vaTscFilename",
            "__vaTscDirname",
            "__vaTscArgv",
            "__vaTscEnv",
            "__vaTscArgs",
        ]
        defer {
            JSSession.vmTeardownLock.withLock {
                maybeCtx = nil
            }
        }
        return autoreleasepool {
        guard let ctx = maybeCtx else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create disposable JSContext for tsc\n")
        }
        defer {
            for key in injectedGlobalKeys {
                ctx.globalObject?.deleteProperty(key)
            }
            ctx.exceptionHandler = nil
            if let globalRef = ctx.jsGlobalContextRef {
                JSGarbageCollect(globalRef)
            }
        }

        final class CaptureState {
            var stdout = ""
            var stderr = ""
            var exitCode: Int32?
            var jsException: String?
        }
        let state = CaptureState()

        ctx.exceptionHandler = { _, exc in
            let message = exc?.toString() ?? "Unknown TypeScript compiler error"
            if message.contains("__VA_TSC_EXIT__:") {
                return
            }
            if let stack = exc?.objectForKeyedSubscript("stack")?.toString(), !stack.isEmpty, stack != "undefined" {
                state.jsException = "\(message)\n\(stack)"
            } else {
                state.jsException = message
            }
        }

        let resolveSafe: (String) -> String? = { [weak ctx] rawPath in
            switch sandbox.resolvePath(rawPath, relativeTo: cwd) {
            case let .success(safe):
                return safe
            case let .failure(err):
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: err.localizedDescription, in: ctx)
                }
                return nil
            }
        }

        let writeStdout: @convention(block) (String) -> Void = { text in
            state.stdout += text
        }
        let writeStderr: @convention(block) (String) -> Void = { text in
            state.stderr += text
        }
        let setExitCode: @convention(block) (Int32) -> Void = { code in
            state.exitCode = code
        }

        let existsSync: @convention(block) (String) -> Bool = { rawPath in
            guard case let .success(safe) = sandbox.resolvePath(rawPath, relativeTo: cwd) else {
                return false
            }
            return FileManager.default.fileExists(atPath: safe)
        }

        let readFileText: @convention(block) (String) -> Any = { [weak ctx] rawPath in
            guard let safe = resolveSafe(rawPath) else { return NSNull() }
            do {
                return try String(contentsOfFile: safe, encoding: .utf8)
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, open '\(rawPath)'", in: ctx)
                }
                return NSNull()
            }
        }

        let readFileBytes: @convention(block) (String) -> JSValue = { [weak ctx] rawPath in
            guard let ctx else { return JSValue() }
            guard let safe = resolveSafe(rawPath) else { return JSValue(nullIn: ctx) }
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: safe))
                return JSEventLoop.makeUint8Array(from: data, in: ctx)
            } catch {
                ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, open '\(rawPath)'", in: ctx)
                return JSValue(nullIn: ctx)
            }
        }

        let isGitProtected: (String) -> Bool = { safePath in
            let lower = safePath.lowercased()
            return lower.contains("/.git/") || lower.hasSuffix("/.git")
        }

        let checkPath: @convention(block) (String, Bool) -> Bool = { [weak ctx] rawPath, forWrite in
            guard let safe = resolveSafe(rawPath) else { return false }
            if forWrite && isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to write inside .git directory", in: ctx)
                }
                return false
            }
            return true
        }

        let writeFileText: @convention(block) (String, String) -> Bool = { [weak ctx] rawPath, content in
            guard let safe = resolveSafe(rawPath) else { return false }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to write inside .git directory", in: ctx)
                }
                return false
            }
            do {
                let parent = (safe as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                try content.write(toFile: safe, atomically: true, encoding: .utf8)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: failed to write '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let writeFileBase64: @convention(block) (String, String) -> Bool = { [weak ctx] rawPath, b64 in
            guard let safe = resolveSafe(rawPath) else { return false }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to write inside .git directory", in: ctx)
                }
                return false
            }
            let data: Data
            if b64.isEmpty {
                data = Data()
            } else if let decoded = Data(base64Encoded: b64) {
                data = decoded
            } else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: invalid base64 payload for '\(rawPath)'", in: ctx)
                }
                return false
            }
            do {
                let parent = (safe as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                try data.write(to: URL(fileURLWithPath: safe), options: .atomic)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: failed to write '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let renameSync: @convention(block) (String, String) -> Bool = { [weak ctx] oldPath, newPath in
            guard let oldSafe = resolveSafe(oldPath), let newSafe = resolveSafe(newPath) else { return false }
            if isGitProtected(oldSafe) || isGitProtected(newSafe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to mutate inside .git directory", in: ctx)
                }
                return false
            }
            let fm = FileManager.default
            guard fm.fileExists(atPath: oldSafe) else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, rename '\(oldPath)'", in: ctx)
                }
                return false
            }
            do {
                let parent = (newSafe as NSString).deletingLastPathComponent
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: newSafe) {
                    try fm.removeItem(atPath: newSafe)
                }
                try fm.moveItem(atPath: oldSafe, toPath: newSafe)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: rename failed '\(oldPath)' -> '\(newPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let copyFileSync: @convention(block) (String, String) -> Bool = { [weak ctx] srcPath, destPath in
            guard let srcSafe = resolveSafe(srcPath), let destSafe = resolveSafe(destPath) else { return false }
            if isGitProtected(destSafe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to write inside .git directory", in: ctx)
                }
                return false
            }
            let fm = FileManager.default
            guard fm.fileExists(atPath: srcSafe) else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, copyfile '\(srcPath)'", in: ctx)
                }
                return false
            }
            do {
                let parent = (destSafe as NSString).deletingLastPathComponent
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: destSafe) {
                    try fm.removeItem(atPath: destSafe)
                }
                try fm.copyItem(atPath: srcSafe, toPath: destSafe)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: copyfile failed '\(srcPath)' -> '\(destPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let containsGitEntry: (String) -> Bool = { safePath in
            if isGitProtected(safePath) { return true }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safePath, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            if fm.fileExists(atPath: (safePath as NSString).appendingPathComponent(".git")) {
                return true
            }
            if let enumerator = fm.enumerator(atPath: safePath) {
                while let rel = enumerator.nextObject() as? String {
                    let lowerRel = rel.lowercased()
                    if lowerRel == ".git" || lowerRel.hasPrefix(".git/") || lowerRel.contains("/.git/") || lowerRel.hasSuffix("/.git") {
                        return true
                    }
                }
            }
            return false
        }

        let rmSync: @convention(block) (String, Bool, Bool) -> Bool = { [weak ctx] rawPath, recursive, force in
            guard let safe = resolveSafe(rawPath) else { return false }
            if safe == sandbox.resolvedRoot {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to remove sandbox root", in: ctx)
                }
                return false
            }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to remove inside .git directory", in: ctx)
                }
                return false
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safe, isDirectory: &isDir) else {
                if force { return true }
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, rm '\(rawPath)'", in: ctx)
                }
                return false
            }
            if isDir.boolValue && !recursive {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EISDIR: illegal operation on a directory, rm '\(rawPath)'", in: ctx)
                }
                return false
            }
            if isDir.boolValue && recursive && containsGitEntry(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to recursively remove directory containing .git", in: ctx)
                }
                return false
            }
            do {
                try fm.removeItem(atPath: safe)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: rm failed for '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let rmdirSync: @convention(block) (String, Bool) -> Bool = { [weak ctx] rawPath, recursive in
            guard let safe = resolveSafe(rawPath) else { return false }
            if safe == sandbox.resolvedRoot {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to remove sandbox root", in: ctx)
                }
                return false
            }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to remove inside .git directory", in: ctx)
                }
                return false
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safe, isDirectory: &isDir) else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, rmdir '\(rawPath)'", in: ctx)
                }
                return false
            }
            if !isDir.boolValue {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOTDIR: not a directory, rmdir '\(rawPath)'", in: ctx)
                }
                return false
            }
            if recursive {
                if containsGitEntry(safe) {
                    if let ctx {
                        ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to recursively remove directory containing .git", in: ctx)
                    }
                    return false
                }
            } else {
                let entries = (try? fm.contentsOfDirectory(atPath: safe)) ?? []
                if !entries.isEmpty {
                    if let ctx {
                        ctx.exception = JSValue(newErrorFromMessage: "ENOTEMPTY: directory not empty, rmdir '\(rawPath)'", in: ctx)
                    }
                    return false
                }
            }
            do {
                try fm.removeItem(atPath: safe)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: rmdir failed for '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let mkdirSync: @convention(block) (String, Bool) -> Bool = { [weak ctx] rawPath, recursive in
            guard let safe = resolveSafe(rawPath) else { return false }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to create directory inside .git", in: ctx)
                }
                return false
            }
            do {
                try FileManager.default.createDirectory(atPath: safe, withIntermediateDirectories: recursive)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: mkdir failed for '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let unlinkSync: @convention(block) (String) -> Bool = { [weak ctx] rawPath in
            guard let safe = resolveSafe(rawPath) else { return false }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to unlink inside .git directory", in: ctx)
                }
                return false
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: safe, isDirectory: &isDir) else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, unlink '\(rawPath)'", in: ctx)
                }
                return false
            }
            if isDir.boolValue {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EPERM: operation not permitted, unlink '\(rawPath)'", in: ctx)
                }
                return false
            }
            do {
                try FileManager.default.removeItem(atPath: safe)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EIO: unlink failed for '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let statSync: @convention(block) (String, Bool) -> Any = { rawPath, followSymlinks in
            guard case let .success(safe) = sandbox.resolvePath(rawPath, relativeTo: cwd) else {
                return NSNull()
            }
            var st = stat()
            let rc = followSymlinks ? stat(safe, &st) : lstat(safe, &st)
            guard rc == 0 else {
                return NSNull()
            }
            let mode = st.st_mode & S_IFMT
            let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
            return [
                "size": Int64(st.st_size),
                "mode": Int(st.st_mode),
                "mtimeMs": mtimeMs,
                "_isFile": mode == S_IFREG,
                "_isDirectory": mode == S_IFDIR,
                "_isSymbolicLink": mode == S_IFLNK,
            ]
        }

        let readdirSync: @convention(block) (String, Bool) -> Any = { [weak ctx] rawPath, withFileTypes in
            guard let safe = resolveSafe(rawPath) else { return NSNull() }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safe, isDirectory: &isDir), isDir.boolValue else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such directory, scandir '\(rawPath)'", in: ctx)
                }
                return NSNull()
            }
            do {
                let names = try fm.contentsOfDirectory(atPath: safe).sorted()
                if !withFileTypes {
                    return names
                }
                return names.map { name -> [String: Any] in
                    let full = (safe as NSString).appendingPathComponent(name)
                    var st = stat()
                    var isFile = false
                    var isSubdir = false
                    var isSymlink = false
                    if lstat(full, &st) == 0 {
                        let mode = st.st_mode & S_IFMT
                        isFile = mode == S_IFREG
                        isSubdir = mode == S_IFDIR
                        isSymlink = mode == S_IFLNK
                    }
                    return [
                        "name": name,
                        "_isFile": isFile,
                        "_isDirectory": isSubdir,
                        "_isSymbolicLink": isSymlink,
                    ]
                }
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "scandir failed for '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return NSNull()
            }
        }

        let realpathSync: @convention(block) (String) -> Any = { [weak ctx] rawPath in
            guard let safe = resolveSafe(rawPath) else { return NSNull() }
            guard FileManager.default.fileExists(atPath: safe) else {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: no such file or directory, realpath '\(rawPath)'", in: ctx)
                }
                return NSNull()
            }
            return safe
        }

        let utimesSync: @convention(block) (String, Double, Double) -> Void = { [weak ctx] rawPath, atimeSec, mtimeSec in
            guard let safe = resolveSafe(rawPath) else { return }
            if isGitProtected(safe) {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "EACCES: refusing to update timestamps inside .git directory", in: ctx)
                }
                return
            }
            var times = [
                timeval(tv_sec: Int(atimeSec), tv_usec: 0),
                timeval(tv_sec: Int(mtimeSec), tv_usec: 0),
            ]
            _ = utimes(safe, &times)
        }

        let sha256Hex: @convention(block) (String) -> String = { input in
            let digest = SHA256.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }

        ctx.setObject(writeStdout, forKeyedSubscript: "__vaTscStdout" as NSString)
        ctx.setObject(writeStderr, forKeyedSubscript: "__vaTscStderr" as NSString)
        ctx.setObject(setExitCode, forKeyedSubscript: "__vaTscExit" as NSString)
        ctx.setObject(existsSync, forKeyedSubscript: "__vaTscExists" as NSString)
        ctx.setObject(checkPath, forKeyedSubscript: "__vaTscCheckPath" as NSString)
        ctx.setObject(readFileText, forKeyedSubscript: "__vaTscReadFile" as NSString)
        ctx.setObject(readFileBytes, forKeyedSubscript: "__vaTscReadFileBytes" as NSString)
        ctx.setObject(writeFileText, forKeyedSubscript: "__vaTscWriteFile" as NSString)
        ctx.setObject(writeFileBase64, forKeyedSubscript: "__vaTscWriteFileBase64" as NSString)
        ctx.setObject(mkdirSync, forKeyedSubscript: "__vaTscMkdir" as NSString)
        ctx.setObject(unlinkSync, forKeyedSubscript: "__vaTscUnlink" as NSString)
        ctx.setObject(rmSync, forKeyedSubscript: "__vaTscRm" as NSString)
        ctx.setObject(rmdirSync, forKeyedSubscript: "__vaTscRmdir" as NSString)
        ctx.setObject(renameSync, forKeyedSubscript: "__vaTscRename" as NSString)
        ctx.setObject(copyFileSync, forKeyedSubscript: "__vaTscCopyFile" as NSString)
        ctx.setObject(statSync, forKeyedSubscript: "__vaTscStat" as NSString)
        ctx.setObject(readdirSync, forKeyedSubscript: "__vaTscReaddir" as NSString)
        ctx.setObject(realpathSync, forKeyedSubscript: "__vaTscRealpath" as NSString)
        ctx.setObject(utimesSync, forKeyedSubscript: "__vaTscUtimes" as NSString)
        ctx.setObject(sha256Hex, forKeyedSubscript: "__vaTscSha256" as NSString)
        ctx.setObject(cwd, forKeyedSubscript: "__vaTscCwd" as NSString)
        ctx.setObject(tsLibPath, forKeyedSubscript: "__vaTscFilename" as NSString)
        ctx.setObject((tsLibPath as NSString).deletingLastPathComponent, forKeyedSubscript: "__vaTscDirname" as NSString)
        ctx.setObject(["node", tsLibPath] + args, forKeyedSubscript: "__vaTscArgv" as NSString)
        ctx.setObject(env, forKeyedSubscript: "__vaTscEnv" as NSString)
        ctx.setObject(args, forKeyedSubscript: "__vaTscArgs" as NSString)

        _ = ctx.evaluateScript(bootstrapJS)
        if let err = state.jsException {
            return JSExecutionResult(exitCode: 1, stdout: state.stdout, stderr: "\(state.stderr)\(err)\n")
        }

        _ = ctx.evaluateScript(tsSource, withSourceURL: URL(fileURLWithPath: tsLibPath))
        if let err = state.jsException {
            return JSExecutionResult(exitCode: 1, stdout: state.stdout, stderr: "\(state.stderr)\(err)\n")
        }

        _ = ctx.evaluateScript(driverJS)
        if let err = state.jsException {
            return JSExecutionResult(exitCode: 1, stdout: state.stdout, stderr: "\(state.stderr)\(err)\n")
        }

        let code = state.exitCode ?? 0
        if code != 0 && state.stderr.isEmpty && !state.stdout.isEmpty {
            return JSExecutionResult(exitCode: code, stdout: "", stderr: state.stdout)
        }
        return JSExecutionResult(exitCode: code, stdout: state.stdout, stderr: state.stderr)
        }
    }

    private static let bootstrapJS = #"""
    (function() {
        var g = globalThis;
        g.global = g;
        g.__filename = __vaTscFilename;
        g.__dirname = __vaTscDirname;
        g.module = { exports: {} };
        g.exports = g.module.exports;

        g.setTimeout = function(fn) {
            if (typeof fn === "function") {
                var extra = Array.prototype.slice.call(arguments, 2);
                fn.apply(null, extra);
            }
            return 1;
        };
        g.clearTimeout = function() {};
        g.setInterval = function() { return 1; };
        g.clearInterval = function() {};

        if (typeof g.performance === "undefined") {
            g.performance = {
                now: function() { return Date.now(); }
            };
        }

        if (typeof g.Buffer === "undefined") {
            function encodeUTF8Bytes(str) {
                var utf8 = unescape(encodeURIComponent(str));
                var arr = new Uint8Array(utf8.length);
                for (var i = 0; i < utf8.length; i++) arr[i] = utf8.charCodeAt(i);
                return arr;
            }
            function decodeUTF8Bytes(bytes) {
                var s = "";
                for (var i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
                try {
                    return decodeURIComponent(escape(s));
                } catch (_) {
                    return s;
                }
            }
            function MiniBuffer(arg) {
                var bytes;
                if (typeof arg === "string") {
                    bytes = encodeUTF8Bytes(arg);
                } else if (arg instanceof Uint8Array) {
                    bytes = new Uint8Array(arg);
                } else if (Array.isArray(arg) || (arg && typeof arg.length === "number")) {
                    bytes = new Uint8Array(arg.length);
                    for (var i = 0; i < arg.length; i++) bytes[i] = arg[i] & 0xff;
                } else {
                    bytes = new Uint8Array(0);
                }
                this._bytes = bytes;
                this.length = bytes.length;
                for (var j = 0; j < bytes.length; j++) {
                    this[j] = bytes[j];
                }
            }
            MiniBuffer.from = function(val, enc) {
                if (typeof val === "string" && enc) {
                    var norm = String(enc).toLowerCase();
                    if (norm === "base64") return new MiniBuffer(decodeBase64Bytes(val));
                    if (norm === "hex") {
                        var hexClean = val.replace(/[^0-9a-fA-F]/g, "");
                        var hexOut = new Uint8Array(Math.floor(hexClean.length / 2));
                        for (var h = 0; h < hexOut.length; h++) {
                            hexOut[h] = parseInt(hexClean.substr(h * 2, 2), 16) & 0xff;
                        }
                        return new MiniBuffer(hexOut);
                    }
                    if (norm === "latin1" || norm === "binary") {
                        var rawOut = new Uint8Array(val.length);
                        for (var r = 0; r < val.length; r++) rawOut[r] = val.charCodeAt(r) & 0xff;
                        return new MiniBuffer(rawOut);
                    }
                }
                return new MiniBuffer(val);
            };
            MiniBuffer.alloc = function(n) { return new MiniBuffer(new Uint8Array(n)); };
            MiniBuffer.allocUnsafe = function(n) { return new MiniBuffer(new Uint8Array(n)); };
            MiniBuffer.byteLength = function(val, enc) {
                if (typeof val === "string") return MiniBuffer.from(val, enc).length;
                if (val instanceof ArrayBuffer) return val.byteLength;
                if (ArrayBuffer.isView(val)) return val.byteLength;
                if (val && typeof val.byteLength === "number") return val.byteLength;
                if (val && typeof val.length === "number") return val.length;
                return 0;
            };
            MiniBuffer.concat = function(list, totalLength) {
                var arrays = [];
                var len = 0;
                for (var i = 0; i < list.length; i++) {
                    var item = list[i];
                    var bytes = item instanceof MiniBuffer ? item._bytes : (item instanceof Uint8Array ? item : new Uint8Array(item));
                    arrays.push(bytes);
                    len += bytes.length;
                }
                var outLen = typeof totalLength === "number" ? totalLength : len;
                var out = new Uint8Array(outLen);
                var offset = 0;
                for (var j = 0; j < arrays.length && offset < outLen; j++) {
                    var chunk = arrays[j];
                    var copyLen = Math.min(chunk.length, outLen - offset);
                    out.set(chunk.subarray(0, copyLen), offset);
                    offset += copyLen;
                }
                return new MiniBuffer(out);
            };
            MiniBuffer.isBuffer = function(v) { return v instanceof MiniBuffer || v instanceof Uint8Array; };
            MiniBuffer.prototype.set = function(src, offset) {
                var off = offset || 0;
                var bytes = src instanceof MiniBuffer ? src._bytes : src;
                this._bytes.set(bytes, off);
                for (var i = 0; i < bytes.length && (off + i) < this._bytes.length; i++) {
                    this[off + i] = this._bytes[off + i];
                }
            };
            MiniBuffer.prototype.copy = function(target, targetStart, sourceStart, sourceEnd) {
                var tStart = Math.max(0, targetStart || 0);
                var sStart = Math.max(0, sourceStart || 0);
                var sEnd = sourceEnd === undefined ? this._bytes.length : sourceEnd;
                var slice = this._bytes.subarray(sStart, sEnd);
                var targetBytes = target instanceof MiniBuffer ? target._bytes : target;
                var count = Math.min(slice.length, Math.max(0, targetBytes.length - tStart));
                for (var i = 0; i < count; i++) {
                    targetBytes[tStart + i] = slice[i];
                    if (target instanceof MiniBuffer) {
                        target[tStart + i] = slice[i];
                    }
                }
                return count;
            };
            MiniBuffer.prototype.subarray = function(start, end) {
                return new MiniBuffer(this._bytes.subarray(start || 0, end));
            };
            MiniBuffer.prototype.toString = function(enc, start, end) {
                var slice = (start !== undefined || end !== undefined)
                    ? this._bytes.subarray(start || 0, end)
                    : this._bytes;
                var normEnc = enc ? String(enc).toLowerCase() : "utf8";
                if (normEnc === "base64") {
                    return encodeBase64Bytes(slice);
                }
                if (normEnc === "hex") {
                    var hex = "";
                    for (var i = 0; i < slice.length; i++) {
                        hex += slice[i].toString(16).padStart(2, "0");
                    }
                    return hex;
                }
                if (normEnc === "latin1" || normEnc === "binary") {
                    var raw = "";
                    for (var j = 0; j < slice.length; j++) raw += String.fromCharCode(slice[j]);
                    return raw;
                }
                return decodeUTF8Bytes(slice);
            };
            g.Buffer = MiniBuffer;
        }

        var pathMod = {
            sep: "/",
            delimiter: ":",
            isAbsolute: function(p) { return typeof p === "string" && p.charCodeAt(0) === 47; },
            normalize: function(p) {
                if (!p) return ".";
                var isAbs = p.charCodeAt(0) === 47;
                var parts = p.split("/");
                var out = [];
                for (var i = 0; i < parts.length; i++) {
                    var seg = parts[i];
                    if (!seg || seg === ".") continue;
                    if (seg === "..") {
                        if (out.length > 0 && out[out.length - 1] !== "..") {
                            out.pop();
                        } else if (!isAbs) {
                            out.push("..");
                        }
                    } else {
                        out.push(seg);
                    }
                }
                var joined = out.join("/");
                return (isAbs ? "/" : "") + (joined || (isAbs ? "" : "."));
            },
            join: function() {
                var parts = [];
                for (var i = 0; i < arguments.length; i++) {
                    if (arguments[i]) parts.push(String(arguments[i]));
                }
                return pathMod.normalize(parts.join("/"));
            },
            resolve: function() {
                var resolved = "";
                for (var i = arguments.length - 1; i >= 0; i--) {
                    var p = arguments[i];
                    if (!p) continue;
                    resolved = resolved ? (p + "/" + resolved) : String(p);
                    if (p.charCodeAt(0) === 47) break;
                }
                if (resolved.charCodeAt(0) !== 47) {
                    resolved = __vaTscCwd + (resolved ? "/" + resolved : "");
                }
                return pathMod.normalize(resolved);
            },
            dirname: function(p) {
                if (!p) return ".";
                var norm = p.length > 1 && p.endsWith("/") ? p.slice(0, -1) : p;
                var idx = norm.lastIndexOf("/");
                if (idx < 0) return ".";
                if (idx === 0) return "/";
                return norm.slice(0, idx);
            },
            basename: function(p, ext) {
                var norm = p.length > 1 && p.endsWith("/") ? p.slice(0, -1) : p;
                var idx = norm.lastIndexOf("/");
                var base = idx >= 0 ? norm.slice(idx + 1) : norm;
                if (ext && base.endsWith(ext)) {
                    return base.slice(0, base.length - ext.length);
                }
                return base;
            },
            extname: function(p) {
                var base = pathMod.basename(p);
                var idx = base.lastIndexOf(".");
                return idx > 0 ? base.slice(idx) : "";
            },
            relative: function(from, to) {
                var f = pathMod.resolve(from).split("/").filter(Boolean);
                var t = pathMod.resolve(to).split("/").filter(Boolean);
                var i = 0;
                while (i < f.length && i < t.length && f[i] === t[i]) i++;
                var ups = [];
                for (var j = i; j < f.length; j++) ups.push("..");
                return ups.concat(t.slice(i)).join("/");
            }
        };
        pathMod.posix = pathMod;

        function makeStatObj(raw) {
            if (!raw) return null;
            return {
                size: raw.size,
                mode: raw.mode,
                mtimeMs: raw.mtimeMs,
                mtime: new Date(raw.mtimeMs),
                isFile: function() { return Boolean(raw._isFile); },
                isDirectory: function() { return Boolean(raw._isDirectory); },
                isSymbolicLink: function() { return Boolean(raw._isSymbolicLink); }
            };
        }

        function makeRealpathFn() {
            var fn = function(p) { return __vaTscRealpath(String(p)); };
            fn.native = fn;
            return fn;
        }

        var B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        function encodeBase64Bytes(bytes) {
            var out = "";
            for (var i = 0; i < bytes.length; i += 3) {
                var b0 = bytes[i];
                var has1 = (i + 1) < bytes.length;
                var has2 = (i + 2) < bytes.length;
                var b1 = has1 ? bytes[i + 1] : 0;
                var b2 = has2 ? bytes[i + 2] : 0;
                var n = (b0 << 16) | (b1 << 8) | b2;
                out += B64_CHARS[(n >> 18) & 63];
                out += B64_CHARS[(n >> 12) & 63];
                out += has1 ? B64_CHARS[(n >> 6) & 63] : "=";
                out += has2 ? B64_CHARS[n & 63] : "=";
            }
            return out;
        }
        function decodeBase64Bytes(str) {
            var clean = String(str).replace(/[^A-Za-z0-9+/=]/g, "");
            if (!clean.length) return new Uint8Array(0);
            while (clean.length % 4 !== 0) clean += "=";
            var len = clean.length;
            var pad = clean.endsWith("==") ? 2 : (clean.endsWith("=") ? 1 : 0);
            var outLen = Math.max(0, Math.floor((len * 3) / 4) - pad);
            var out = new Uint8Array(outLen);
            var p = 0;
            for (var i = 0; i < len; i += 4) {
                var c0 = Math.max(0, B64_CHARS.indexOf(clean[i]));
                var c1 = Math.max(0, B64_CHARS.indexOf(clean[i + 1]));
                var c2 = clean[i + 2] === "=" ? 0 : Math.max(0, B64_CHARS.indexOf(clean[i + 2]));
                var c3 = clean[i + 3] === "=" ? 0 : Math.max(0, B64_CHARS.indexOf(clean[i + 3]));
                var n = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
                if (p < out.length) out[p++] = (n >> 16) & 255;
                if (p < out.length) out[p++] = (n >> 8) & 255;
                if (p < out.length) out[p++] = n & 255;
            }
            return out;
        }
        function attachErrorCode(err, fallbackCode) {
            if (!err || typeof err !== "object") return err;
            if (!err.code) {
                var msg = String(err.message || err);
                if (/^sandbox error:/i.test(msg)) {
                    err.code = "EACCES";
                } else {
                    var match = msg.match(/^(ENOENT|EACCES|EEXIST|EBADF|EISDIR|ENOTDIR|ENOTEMPTY|EPERM|EIO)\b/);
                    err.code = match ? match[1] : (fallbackCode || "EIO");
                }
            }
            return err;
        }
        function makeFSError(code, message) {
            var err = new Error(code + ": " + message);
            err.code = code;
            return err;
        }
        function toUint8Bytes(data) {
            if (typeof data === "string") {
                var utf8 = unescape(encodeURIComponent(data));
                var arr = new Uint8Array(utf8.length);
                for (var i = 0; i < utf8.length; i++) arr[i] = utf8.charCodeAt(i);
                return arr;
            }
            if (data && data._bytes instanceof Uint8Array) return data._bytes;
            if (data instanceof Uint8Array) return data;
            if (ArrayBuffer.isView(data)) {
                return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
            }
            var fallback = String(data);
            return toUint8Bytes(fallback);
        }

        var FS_CONSTANTS = {
            F_OK: 0,
            R_OK: 4,
            W_OK: 2,
            X_OK: 1,
            O_RDONLY: 0,
            O_WRONLY: 1,
            O_RDWR: 2,
            O_CREAT: 64,
            O_EXCL: 128,
            O_TRUNC: 512,
            O_APPEND: 1024
        };
        var openFDs = Object.create(null);
        var nextFD = 10;

        function parseOpenFlags(flags) {
            var f = flags === undefined || flags === null ? "r" : flags;
            var canRead = false;
            var canWrite = false;
            var create = false;
            var exclusive = false;
            var truncate = false;
            var append = false;
            if (typeof f === "number") {
                var acc = f & 3;
                canRead = (acc === FS_CONSTANTS.O_RDONLY || acc === FS_CONSTANTS.O_RDWR);
                canWrite = (acc === FS_CONSTANTS.O_WRONLY || acc === FS_CONSTANTS.O_RDWR);
                create = Boolean(f & FS_CONSTANTS.O_CREAT);
                exclusive = Boolean(f & FS_CONSTANTS.O_EXCL);
                truncate = Boolean(f & FS_CONSTANTS.O_TRUNC);
                append = Boolean(f & FS_CONSTANTS.O_APPEND);
            } else {
                var s = String(f);
                if (s === "r" || s === "rs" || s === "sr") {
                    canRead = true;
                } else if (s === "r+" || s === "rs+" || s === "sr+") {
                    canRead = true; canWrite = true;
                } else if (s === "w") {
                    canWrite = true; create = true; truncate = true;
                } else if (s === "w+") {
                    canRead = true; canWrite = true; create = true; truncate = true;
                } else if (s === "wx" || s === "xw") {
                    canWrite = true; create = true; exclusive = true; truncate = true;
                } else if (s === "wx+" || s === "xw+") {
                    canRead = true; canWrite = true; create = true; exclusive = true; truncate = true;
                } else if (s === "a") {
                    canWrite = true; create = true; append = true;
                } else if (s === "a+") {
                    canRead = true; canWrite = true; create = true; append = true;
                } else if (s === "ax" || s === "xa") {
                    canWrite = true; create = true; exclusive = true; append = true;
                } else if (s === "ax+" || s === "xa+") {
                    canRead = true; canWrite = true; create = true; exclusive = true; append = true;
                } else {
                    canRead = true;
                }
            }
            return { canRead: canRead, canWrite: canWrite, create: create, exclusive: exclusive, truncate: truncate, append: append };
        }

        function getOpenFD(fd) {
            var entry = openFDs[fd];
            if (!entry) {
                throw makeFSError("EBADF", "bad file descriptor");
            }
            return entry;
        }

        function flushFD(entry) {
            if (!entry.canWrite) return;
            try {
                __vaTscWriteFileBase64(entry.path, encodeBase64Bytes(entry.bytes));
                entry.dirty = false;
                entry.flushed = true;
            } catch (e) {
                throw attachErrorCode(e, "EIO");
            }
        }

        var fsMod = {
            constants: FS_CONSTANTS,
            existsSync: function(p) { return Boolean(__vaTscExists(String(p))); },
            readFileSync: function(p, encOrOpts) {
                try {
                    var enc = typeof encOrOpts === "string"
                        ? encOrOpts
                        : (encOrOpts && typeof encOrOpts === "object" ? encOrOpts.encoding : null);
                    if (enc) {
                        return __vaTscReadFile(String(p));
                    }
                    var bytes = __vaTscReadFileBytes(String(p));
                    return bytes ? g.Buffer.from(bytes) : bytes;
                } catch (e) {
                    throw attachErrorCode(e, "ENOENT");
                }
            },
            writeFileSync: function(p, data) {
                try {
                    if (typeof data === "string") {
                        return __vaTscWriteFile(String(p), data);
                    }
                    return __vaTscWriteFileBase64(String(p), encodeBase64Bytes(toUint8Bytes(data)));
                } catch (e) {
                    throw attachErrorCode(e, "EIO");
                }
            },
            openSync: function(p, flags) {
                var filePath = String(p);
                var mode = parseOpenFlags(flags);
                try {
                    __vaTscCheckPath(filePath, mode.canWrite);
                } catch (e) {
                    throw attachErrorCode(e, "EACCES");
                }
                var exists = Boolean(__vaTscExists(filePath));
                if (mode.exclusive && exists) {
                    throw makeFSError("EEXIST", "file already exists, open '" + filePath + "'");
                }
                if (!exists && !mode.create) {
                    throw makeFSError("ENOENT", "no such file or directory, open '" + filePath + "'");
                }
                var initialBytes = new Uint8Array(0);
                if (exists && !mode.truncate) {
                    try {
                        var raw = __vaTscReadFileBytes(filePath);
                        if (raw) {
                            initialBytes = new Uint8Array(raw);
                        }
                    } catch (e) {
                        throw attachErrorCode(e, "ENOENT");
                    }
                }
                var fd = nextFD++;
                openFDs[fd] = {
                    path: filePath,
                    canRead: mode.canRead,
                    canWrite: mode.canWrite,
                    append: mode.append,
                    bytes: initialBytes,
                    pos: mode.append ? initialBytes.length : 0,
                    dirty: mode.truncate || (mode.create && !exists),
                    flushed: false
                };
                return fd;
            },
            writeSync: function(fd, data, offsetOrPosition, lengthOrEncoding, position) {
                var entry = getOpenFD(fd);
                if (!entry.canWrite) {
                    throw makeFSError("EBADF", "file descriptor not open for writing");
                }
                var srcBytes;
                var writePos;
                if (typeof data === "string") {
                    var strEnc = typeof lengthOrEncoding === "string" ? lengthOrEncoding : "utf8";
                    srcBytes = g.Buffer.from(data, strEnc)._bytes;
                    writePos = typeof offsetOrPosition === "number" ? offsetOrPosition : (entry.append ? entry.bytes.length : entry.pos);
                } else {
                    var bufBytes = toUint8Bytes(data);
                    var off = typeof offsetOrPosition === "number" ? offsetOrPosition : 0;
                    var len = typeof lengthOrEncoding === "number" ? lengthOrEncoding : Math.max(0, bufBytes.length - off);
                    srcBytes = bufBytes.subarray(off, off + len);
                    writePos = typeof position === "number" ? position : (entry.append ? entry.bytes.length : entry.pos);
                }
                if (writePos < 0) writePos = 0;
                var requiredLen = Math.max(entry.bytes.length, writePos + srcBytes.length);
                if (requiredLen > entry.bytes.length) {
                    var grown = new Uint8Array(requiredLen);
                    grown.set(entry.bytes, 0);
                    entry.bytes = grown;
                }
                entry.bytes.set(srcBytes, writePos);
                entry.pos = writePos + srcBytes.length;
                entry.dirty = true;
                flushFD(entry);
                return srcBytes.length;
            },
            readSync: function(fd, buffer, offset, length, position) {
                var entry = getOpenFD(fd);
                if (!entry.canRead) {
                    throw makeFSError("EBADF", "file descriptor not open for reading");
                }
                var bufOffset = typeof offset === "number" ? Math.max(0, offset) : 0;
                var targetBytes = buffer && buffer._bytes instanceof Uint8Array ? buffer._bytes : buffer;
                var maxLen = typeof length === "number" ? Math.max(0, length) : Math.max(0, targetBytes.length - bufOffset);
                var readPos = typeof position === "number" ? Math.max(0, position) : entry.pos;
                if (readPos >= entry.bytes.length || maxLen <= 0) {
                    return 0;
                }
                var count = Math.min(maxLen, entry.bytes.length - readPos, Math.max(0, targetBytes.length - bufOffset));
                for (var i = 0; i < count; i++) {
                    var b = entry.bytes[readPos + i];
                    targetBytes[bufOffset + i] = b;
                    if (buffer && buffer._bytes instanceof Uint8Array) {
                        buffer[bufOffset + i] = b;
                    }
                }
                if (typeof position !== "number") {
                    entry.pos = readPos + count;
                }
                return count;
            },
            fstatSync: function(fd) {
                var entry = getOpenFD(fd);
                if (entry.dirty) {
                    flushFD(entry);
                }
                return fsMod.statSync(entry.path);
            },
            fsyncSync: function(fd) {
                var entry = getOpenFD(fd);
                if (entry.dirty) {
                    flushFD(entry);
                }
            },
            closeSync: function(fd) {
                var entry = getOpenFD(fd);
                if (entry.canWrite && (entry.dirty || !entry.flushed)) {
                    flushFD(entry);
                }
                delete openFDs[fd];
            },
            mkdirSync: function(p, opts) {
                try {
                    var recursive = Boolean(opts && typeof opts === "object" && opts.recursive);
                    return __vaTscMkdir(String(p), recursive);
                } catch (e) {
                    throw attachErrorCode(e, "EIO");
                }
            },
            unlinkSync: function(p) {
                try {
                    return __vaTscUnlink(String(p));
                } catch (e) {
                    throw attachErrorCode(e, "ENOENT");
                }
            },
            rmSync: function(p, opts) {
                try {
                    var recursive = Boolean(opts && typeof opts === "object" && opts.recursive);
                    var force = Boolean(opts && typeof opts === "object" && opts.force);
                    return __vaTscRm(String(p), recursive, force);
                } catch (e) {
                    throw attachErrorCode(e, "ENOENT");
                }
            },
            rmdirSync: function(p, opts) {
                try {
                    var recursive = Boolean(opts && typeof opts === "object" && opts.recursive);
                    return __vaTscRmdir(String(p), recursive);
                } catch (e) {
                    throw attachErrorCode(e, "ENOENT");
                }
            },
            renameSync: function(oldPath, newPath) {
                try {
                    return __vaTscRename(String(oldPath), String(newPath));
                } catch (e) {
                    throw attachErrorCode(e, "EIO");
                }
            },
            copyFileSync: function(src, dest) {
                try {
                    return __vaTscCopyFile(String(src), String(dest));
                } catch (e) {
                    throw attachErrorCode(e, "EIO");
                }
            },
            statSync: function(p, opts) {
                var raw = __vaTscStat(String(p), true);
                if (!raw) {
                    if (opts && opts.throwIfNoEntry === false) return undefined;
                    throw makeFSError("ENOENT", "no such file or directory, stat '" + p + "'");
                }
                return makeStatObj(raw);
            },
            lstatSync: function(p, opts) {
                var raw = __vaTscStat(String(p), false);
                if (!raw) {
                    if (opts && opts.throwIfNoEntry === false) return undefined;
                    throw makeFSError("ENOENT", "no such file or directory, lstat '" + p + "'");
                }
                return makeStatObj(raw);
            },
            readdirSync: function(p, opts) {
                try {
                    var withFileTypes = Boolean(opts && typeof opts === "object" && opts.withFileTypes);
                    var items = __vaTscReaddir(String(p), withFileTypes);
                    if (!withFileTypes || !Array.isArray(items)) return items;
                    return items.map(function(d) {
                        return {
                            name: d.name,
                            isFile: function() { return Boolean(d._isFile); },
                            isDirectory: function() { return Boolean(d._isDirectory); },
                            isSymbolicLink: function() { return Boolean(d._isSymbolicLink); }
                        };
                    });
                } catch (e) {
                    throw attachErrorCode(e, "ENOENT");
                }
            },
            realpathSync: (function() {
                var fn = function(p) {
                    try {
                        return __vaTscRealpath(String(p));
                    } catch (e) {
                        throw attachErrorCode(e, "ENOENT");
                    }
                };
                fn.native = fn;
                return fn;
            })(),
            utimesSync: function(p, atime, mtime) {
                var a = atime instanceof Date ? atime.getTime() / 1000 : Number(atime) || 0;
                var m = mtime instanceof Date ? mtime.getTime() / 1000 : Number(mtime) || 0;
                __vaTscUtimes(String(p), a, m);
            },
            watchFile: function() {},
            unwatchFile: function() {},
            watch: function() { return { close: function() {} }; }
        };

        var osMod = {
            EOL: "\n",
            platform: function() { return "darwin"; },
            arch: function() { return "arm64"; },
            cpus: function() { return [{}, {}]; },
            homedir: function() { return __vaTscCwd; },
            tmpdir: function() { return __vaTscCwd; }
        };

        var cryptoMod = {
            createHash: function() {
                var chunks = [];
                return {
                    update: function(v) { chunks.push(String(v)); return this; },
                    digest: function() { return __vaTscSha256(chunks.join("")); }
                };
            }
        };

        g.process = {
            platform: "darwin",
            arch: "arm64",
            versions: { node: "22.0.0" },
            argv: __vaTscArgv,
            env: __vaTscEnv || {},
            cwd: function() { return __vaTscCwd; },
            nextTick: function(fn) {
                var extra = Array.prototype.slice.call(arguments, 1);
                Promise.resolve().then(function() { fn.apply(null, extra); });
            },
            stdout: {
                columns: 80,
                isTTY: false,
                write: function(s) { __vaTscStdout(String(s)); return true; }
            },
            stderr: {
                columns: 80,
                isTTY: false,
                write: function(s) { __vaTscStderr(String(s)); return true; }
            },
            hrtime: function() { return [0, 0]; },
            memoryUsage: function() { return { heapUsed: 0, rss: 0 }; },
            exit: function(code) {
                __vaTscExit(Number(code) || 0);
            }
        };

        g.require = function(id) {
            switch (id) {
                case "fs":
                case "node:fs":
                    return fsMod;
                case "path":
                case "node:path":
                case "path/posix":
                case "node:path/posix":
                    return pathMod;
                case "os":
                case "node:os":
                    return osMod;
                case "crypto":
                case "node:crypto":
                    return cryptoMod;
                case "perf_hooks":
                case "node:perf_hooks":
                    return { performance: g.performance };
                default:
                    throw new Error("Cannot require '" + id + "' inside tsc sandbox");
            }
        };
    })();
    """#

    private static let driverJS = #"""
    (function() {
        var ts = (globalThis.module && globalThis.module.exports && (typeof globalThis.module.exports.executeCommandLine === "function" || globalThis.module.exports.version))
            ? globalThis.module.exports
            : globalThis.ts;
        if (!ts) {
            throw new Error("typescript.js did not export a TypeScript compiler object");
        }
        var args = Array.isArray(__vaTscArgs) ? __vaTscArgs.slice() : [];
        if (typeof ts.executeCommandLine === "function") {
            if (ts.sys && typeof ts.sys === "object") {
                ts.sys.exit = function(code) {
                    __vaTscExit(Number(code) || 0);
                };
            }
            ts.executeCommandLine(ts.sys, function() {}, args);
        } else if (args.indexOf("--version") >= 0 || args.indexOf("-v") >= 0) {
            __vaTscStdout("Version " + (ts.version || "5.x") + "\n");
            __vaTscExit(0);
        } else {
            throw new Error("typescript.js missing executeCommandLine()");
        }
    })();
    """#
}
