import CryptoKit
import Darwin
import Foundation
import JavaScriptCore
import Security
import SQLite3

/// Installs sandboxed Node.js built-ins, `Bun` globals, and the upgraded `bun:sqlite` / `node:sqlite` bridge.
enum NodeBuiltins {
    static let builtinSpecifiers: Set<String> = [
        "bun",
        "bun:sqlite", "node:sqlite", "better-sqlite3", "sqlite3",
        "node:fs", "fs",
        "node:fs/promises", "fs/promises",
        "node:path", "path", "node:path/posix", "path/posix",
        "node:url", "url",
        "node:buffer", "buffer",
        "node:crypto", "crypto",
        "node:process", "process",
        "node:os", "os",
        "node:events", "events",
        "node:util", "util", "node:util/types", "util/types",
        "node:assert", "assert", "node:assert/strict", "assert/strict",
        "node:module", "module",
        "node:child_process", "child_process",
        "node:stream", "stream",
        "node:stream/promises", "stream/promises",
        "node:stream/web", "stream/web",
        "node:http", "http",
        "node:https", "https",
        "node:net", "net",
        "node:tls", "tls",
        "node:zlib", "zlib",
        "node:worker_threads", "worker_threads",
        "node:async_hooks", "async_hooks",
        "node:timers", "timers",
        "node:timers/promises", "timers/promises",
        "node:perf_hooks", "perf_hooks",
        "node:diagnostics_channel", "diagnostics_channel",
        "node:string_decoder", "string_decoder",
        "node:querystring", "querystring",
        "node:tty", "tty",
        "node:readline", "readline",
        "node:readline/promises", "readline/promises",
        "node:dns", "dns",
        "node:dns/promises", "dns/promises",
        "node:v8", "v8",
        "node:vm", "vm",
        "node:inspector", "inspector", "node:inspector/promises", "inspector/promises",
        "node:test",
    ]

    static func install(on context: JSContext, session: JSSession) {
        installFilesystemBindings(on: context, session: session)
        installPathAndProcessBindings(on: context, session: session)
        installCryptoBindings(on: context, session: session)
        installSQLiteBindings(on: context, session: session)
        installBunBindings(on: context, session: session)
        installModuleHelperBindings(on: context, session: session)
        _ = context.evaluateScript(builtinsJS)
        installStreamBindings(on: context)
        installZlibBindings(on: context, session: session)
        installAsyncHooksBindings(on: context)
        installNetHTTPBindings(on: context, session: session)
        installWorkerThreadsBindings(on: context, session: session)
        installChildProcessBindings(on: context, session: session)
        installMiscBindings(on: context, session: session)
        _ = context.evaluateScript(builtinDispatcherJS)
    }

    static func resolveBuiltinModule(
        specifier: String,
        session: JSSession,
        createRequireFn: @escaping @convention(block) (String) -> JSValue
    ) -> JSValue? {
        guard let ctx = session.context else { return nil }
        ctx.setObject(createRequireFn, forKeyedSubscript: "__vaCreateRequireHook" as NSString)
        return ctx.evaluateScript("__vaGetBuiltinModule(\(jsonStringLiteral(specifier) ?? "\"\""))")
    }

    // MARK: - Filesystem Bindings

    private static func installFilesystemBindings(on context: JSContext, session: JSSession) {
        let resolveSafe: (String) -> String? = { [weak session] rawPath in
            guard let session else { return nil }
            switch session.sandbox.resolvePath(rawPath, relativeTo: session.cwd) {
            case let .success(safe):
                return safe
            case let .failure(err):
                session.throwJS(err.localizedDescription)
                return nil
            }
        }

        let readFileText: @convention(block) (String) -> Any = { [weak session] path in
            guard let session, let safe = resolveSafe(path) else { return NSNull() }
            do {
                return try String(contentsOfFile: safe, encoding: .utf8)
            } catch {
                session.throwJS("ENOENT: no such file or directory, open '\(path)': \(error.localizedDescription)")
                return NSNull()
            }
        }

        let readFileBytes: @convention(block) (String) -> JSValue = { [weak session, weak context] path in
            guard let session, let ctx = context, let safe = resolveSafe(path) else {
                return JSValue(nullIn: context)
            }
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: safe))
                return JSEventLoop.makeUint8Array(from: data, in: ctx)
            } catch {
                session.throwJS("ENOENT: no such file or directory, open '\(path)': \(error.localizedDescription)")
                return JSValue(nullIn: ctx)
            }
        }

        let isGitProtected: (String) -> Bool = { safePath in
            let lower = safePath.lowercased()
            return lower.contains("/.git/") || lower.hasSuffix("/.git")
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

        let checkPath: @convention(block) (String, Bool) -> Bool = { [weak session] rawPath, forWrite in
            guard let session, let safe = resolveSafe(rawPath) else { return false }
            if forWrite && isGitProtected(safe) {
                session.throwJS("EACCES: refusing to write inside .git directory")
                return false
            }
            return true
        }

        let writeFileBytes: @convention(block) (String, JSValue, Bool) -> Int = { [weak session, weak context] path, dataVal, append in
            guard let session, let ctx = context, let safe = resolveSafe(path) else { return -1 }
            if isGitProtected(safe) {
                session.throwJS("EACCES: refusing to write inside .git directory")
                return -1
            }
            let data: Data
            if dataVal.isString {
                data = Data((dataVal.toString() ?? "").utf8)
            } else if let bytes = JSEventLoop.extractBytes(from: dataVal, in: ctx, wasmBridge: session.wasmBridge) {
                data = bytes
            } else {
                session.throwJS("TypeError: The \"data\" argument must be of type string or Uint8Array/Buffer")
                return -1
            }

            let parent = (safe as NSString).deletingLastPathComponent
            do {
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if append && FileManager.default.fileExists(atPath: safe) {
                    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: safe))
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } else {
                    try data.write(to: URL(fileURLWithPath: safe), options: .atomic)
                }
                return data.count
            } catch {
                session.throwJS("EIO: write failed for '\(path)': \(error.localizedDescription)")
                return -1
            }
        }

        let fileExists: @convention(block) (String) -> Bool = { [weak session] path in
            guard let session else { return false }
            guard case let .success(safe) = session.sandbox.resolvePath(path, relativeTo: session.cwd) else {
                return false
            }
            return FileManager.default.fileExists(atPath: safe)
        }

        let mkdirSync: @convention(block) (String, Bool) -> Bool = { [weak session] path, recursive in
            guard let session, let safe = resolveSafe(path) else { return false }
            if isGitProtected(safe) {
                session.throwJS("EACCES: refusing to create directory inside .git")
                return false
            }
            do {
                try FileManager.default.createDirectory(atPath: safe, withIntermediateDirectories: recursive)
                return true
            } catch {
                session.throwJS("EIO: mkdir failed for '\(path)': \(error.localizedDescription)")
                return false
            }
        }

        let rmSync: @convention(block) (String, Bool, Bool) -> Bool = { [weak session] path, recursive, force in
            guard let session, let safe = resolveSafe(path) else { return false }
            if safe == session.sandbox.resolvedRoot {
                session.throwJS("EACCES: refusing to remove sandbox root")
                return false
            }
            if isGitProtected(safe) {
                session.throwJS("EACCES: refusing to remove inside .git directory")
                return false
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safe, isDirectory: &isDir) else {
                if force { return true }
                session.throwJS("ENOENT: no such file or directory, rm '\(path)'")
                return false
            }
            if isDir.boolValue && !recursive {
                session.throwJS("EISDIR: illegal operation on a directory, rm '\(path)'")
                return false
            }
            if isDir.boolValue && recursive && containsGitEntry(safe) {
                session.throwJS("EACCES: refusing to recursively remove directory containing .git")
                return false
            }
            do {
                try fm.removeItem(atPath: safe)
                return true
            } catch {
                if force { return true }
                session.throwJS("EIO: rm failed for '\(path)': \(error.localizedDescription)")
                return false
            }
        }

        let rmdirSync: @convention(block) (String, Bool) -> Bool = { [weak session] path, recursive in
            guard let session, let safe = resolveSafe(path) else { return false }
            if safe == session.sandbox.resolvedRoot {
                session.throwJS("EACCES: refusing to remove sandbox root")
                return false
            }
            if isGitProtected(safe) {
                session.throwJS("EACCES: refusing to remove inside .git directory")
                return false
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safe, isDirectory: &isDir) else {
                session.throwJS("ENOENT: no such file or directory, rmdir '\(path)'")
                return false
            }
            if !isDir.boolValue {
                session.throwJS("ENOTDIR: not a directory, rmdir '\(path)'")
                return false
            }
            if recursive {
                if containsGitEntry(safe) {
                    session.throwJS("EACCES: refusing to recursively remove directory containing .git")
                    return false
                }
            } else {
                let entries = (try? fm.contentsOfDirectory(atPath: safe)) ?? []
                if !entries.isEmpty {
                    session.throwJS("ENOTEMPTY: directory not empty, rmdir '\(path)'")
                    return false
                }
            }
            do {
                try fm.removeItem(atPath: safe)
                return true
            } catch {
                session.throwJS("EIO: rmdir failed for '\(path)': \(error.localizedDescription)")
                return false
            }
        }

        let unlinkSync: @convention(block) (String) -> Bool = { [weak session] path in
            guard let session, let safe = resolveSafe(path) else { return false }
            if isGitProtected(safe) {
                session.throwJS("EACCES: refusing to unlink inside .git directory")
                return false
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: safe, isDirectory: &isDir) else {
                session.throwJS("ENOENT: no such file or directory, unlink '\(path)'")
                return false
            }
            if isDir.boolValue {
                session.throwJS("EPERM: operation not permitted, unlink '\(path)'")
                return false
            }
            do {
                try FileManager.default.removeItem(atPath: safe)
                return true
            } catch {
                session.throwJS("EIO: unlink failed for '\(path)': \(error.localizedDescription)")
                return false
            }
        }

        let readdirSync: @convention(block) (String, Bool, Bool) -> Any = { [weak session] path, withFileTypes, recursive in
            guard let session, let safe = resolveSafe(path) else { return NSNull() }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: safe, isDirectory: &isDir), isDir.boolValue else {
                session.throwJS("ENOENT: no such directory, scandir '\(path)'")
                return NSNull()
            }
            do {
                let items: [String]
                if recursive {
                    items = try fm.subpathsOfDirectory(atPath: safe).sorted()
                } else {
                    items = try fm.contentsOfDirectory(atPath: safe).sorted()
                }
                if !withFileTypes {
                    return items
                }
                return items.map { name -> [String: Any] in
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
                session.throwJS("scandir failed for '\(path)': \(error.localizedDescription)")
                return NSNull()
            }
        }

        let statSync: @convention(block) (String, Bool) -> Any = { [weak session] path, followSymlinks in
            guard let session, let safe = resolveSafe(path) else { return NSNull() }
            var st = stat()
            let rc = followSymlinks ? stat(safe, &st) : lstat(safe, &st)
            guard rc == 0 else {
                session.throwJS("ENOENT: no such file or directory, stat '\(path)'")
                return NSNull()
            }
            let mode = st.st_mode & S_IFMT
            let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
            let birthtimeMs = Double(st.st_birthtimespec.tv_sec) * 1000.0 + Double(st.st_birthtimespec.tv_nsec) / 1_000_000.0
            return [
                "size": Int64(st.st_size),
                "mode": Int(st.st_mode),
                "mtimeMs": mtimeMs,
                "birthtimeMs": birthtimeMs,
                "_isFile": mode == S_IFREG,
                "_isDirectory": mode == S_IFDIR,
                "_isSymbolicLink": mode == S_IFLNK,
            ]
        }

        let copyFileSync: @convention(block) (String, String) -> Bool = { [weak session] src, dest in
            guard let session, let safeSrc = resolveSafe(src), let safeDest = resolveSafe(dest) else { return false }
            if isGitProtected(safeDest) {
                session.throwJS("EACCES: refusing to write inside .git directory")
                return false
            }
            guard FileManager.default.fileExists(atPath: safeSrc) else {
                session.throwJS("ENOENT: no such file or directory, copyfile '\(src)'")
                return false
            }
            do {
                let parent = (safeDest as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: safeDest) {
                    try FileManager.default.removeItem(atPath: safeDest)
                }
                try FileManager.default.copyItem(atPath: safeSrc, toPath: safeDest)
                return true
            } catch {
                session.throwJS("EIO: copyFile failed '\(src)' -> '\(dest)': \(error.localizedDescription)")
                return false
            }
        }

        let renameSync: @convention(block) (String, String) -> Bool = { [weak session] oldPath, newPath in
            guard let session, let safeOld = resolveSafe(oldPath), let safeNew = resolveSafe(newPath) else { return false }
            if isGitProtected(safeOld) || isGitProtected(safeNew) {
                session.throwJS("EACCES: refusing to mutate inside .git directory")
                return false
            }
            guard FileManager.default.fileExists(atPath: safeOld) else {
                session.throwJS("ENOENT: no such file or directory, rename '\(oldPath)'")
                return false
            }
            do {
                let parent = (safeNew as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: safeNew) {
                    try FileManager.default.removeItem(atPath: safeNew)
                }
                try FileManager.default.moveItem(atPath: safeOld, toPath: safeNew)
                return true
            } catch {
                session.throwJS("EIO: rename failed '\(oldPath)' -> '\(newPath)': \(error.localizedDescription)")
                return false
            }
        }

        let realpathSync: @convention(block) (String) -> Any = { [weak session] path in
            guard let session, let safe = resolveSafe(path) else { return NSNull() }
            guard FileManager.default.fileExists(atPath: safe) else {
                session.throwJS("ENOENT: no such file or directory, realpath '\(path)'")
                return NSNull()
            }
            return safe
        }

        let mkdtempSync: @convention(block) (String) -> Any = { [weak session] prefix in
            guard let session else { return NSNull() }
            let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
            for _ in 0..<32 {
                var suffix = ""
                suffix.reserveCapacity(6)
                for _ in 0..<6 {
                    if let ch = alphabet.randomElement() {
                        suffix.append(ch)
                    }
                }
                let candidate = prefix + suffix
                guard let safe = resolveSafe(candidate) else { return NSNull() }
                if isGitProtected(safe) {
                    session.throwJS("EACCES: refusing to create directory inside .git")
                    return NSNull()
                }
                let parent = (safe as NSString).deletingLastPathComponent
                var parentIsDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: parent, isDirectory: &parentIsDir), parentIsDir.boolValue else {
                    session.throwJS("ENOENT: no such file or directory, mkdtemp '\(prefix)'")
                    return NSNull()
                }
                if Darwin.mkdir(safe, 0o700) == 0 {
                    return safe
                }
                let errNo = errno
                if errNo == EEXIST {
                    continue
                }
                let code = errNo == ENOENT ? "ENOENT" : (errNo == EACCES || errNo == EPERM ? "EACCES" : "EIO")
                session.throwJS("\(code): mkdtemp failed for '\(prefix)': \(String(cString: strerror(errNo)))")
                return NSNull()
            }
            session.throwJS("EEXIST: file already exists, mkdtemp '\(prefix)'")
            return NSNull()
        }

        context.setObject(readFileText, forKeyedSubscript: "__vaReadFile" as NSString)
        context.setObject(readFileBytes, forKeyedSubscript: "__vaFSReadBytes" as NSString)
        context.setObject(writeFileBytes, forKeyedSubscript: "__vaFSWriteBytes" as NSString)
        context.setObject(fileExists, forKeyedSubscript: "__vaFileExists" as NSString)
        context.setObject(checkPath, forKeyedSubscript: "__vaFSCheckPath" as NSString)
        context.setObject(mkdirSync, forKeyedSubscript: "__vaFSMkdir" as NSString)
        context.setObject(rmSync, forKeyedSubscript: "__vaFSRm" as NSString)
        context.setObject(rmdirSync, forKeyedSubscript: "__vaFSRmdir" as NSString)
        context.setObject(unlinkSync, forKeyedSubscript: "__vaFSUnlink" as NSString)
        context.setObject(readdirSync, forKeyedSubscript: "__vaFSReaddir" as NSString)
        context.setObject(statSync, forKeyedSubscript: "__vaFSStat" as NSString)
        context.setObject(copyFileSync, forKeyedSubscript: "__vaFSCopy" as NSString)
        context.setObject(renameSync, forKeyedSubscript: "__vaFSRename" as NSString)
        context.setObject(realpathSync, forKeyedSubscript: "__vaFSRealpath" as NSString)
        context.setObject(mkdtempSync, forKeyedSubscript: "__vaFSMkdtemp" as NSString)
    }

    // MARK: - Process & OS Bindings

    private static func installPathAndProcessBindings(on context: JSContext, session: JSSession) {
        let getCwd: @convention(block) () -> String = { [weak session] in
            session?.cwd ?? "/"
        }

        let chdir: @convention(block) (String) -> Bool = { [weak session] dir in
            guard let session else { return false }
            switch session.sandbox.resolvePath(dir, relativeTo: session.cwd) {
            case let .success(safe):
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: safe, isDirectory: &isDir), isDir.boolValue else {
                    session.throwJS("ENOENT: no such file or directory, chdir '\(dir)'")
                    return false
                }
                session.cwd = safe
                return true
            case let .failure(err):
                session.throwJS(err.localizedDescription)
                return false
            }
        }

        let processExit: @convention(block) (Int32) -> Void = { [weak session] code in
            guard let session else { return }
            session.exitCode = code
            session.throwJS("\(JSSession.processExitSentinelPrefix)\(code)")
        }

        let osTmpdir: @convention(block) () -> String = { [weak session] in
            guard let session else { return "/tmp" }
            let tmp = (session.sandbox.resolvedRoot as NSString).appendingPathComponent(".vibearbor-tmp")
            try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
            return tmp
        }

        let osTotalmem: @convention(block) () -> Double = {
            Double(ProcessInfo.processInfo.physicalMemory)
        }

        let osFreemem: @convention(block) () -> Double = {
            #if os(iOS) || os(tvOS) || os(watchOS)
            return Double(os_proc_available_memory())
            #else
            return Double(ProcessInfo.processInfo.physicalMemory / 2)
            #endif
        }

        let osCPUCount: @convention(block) () -> Int = {
            max(1, ProcessInfo.processInfo.activeProcessorCount)
        }

        context.setObject(getCwd, forKeyedSubscript: "__vaGetCwd" as NSString)
        context.setObject(chdir, forKeyedSubscript: "__vaChdir" as NSString)
        context.setObject(processExit, forKeyedSubscript: "__vaProcessExit" as NSString)
        context.setObject(osTmpdir, forKeyedSubscript: "__vaOSTmpdir" as NSString)
        context.setObject(osTotalmem, forKeyedSubscript: "__vaOSTotalmem" as NSString)
        context.setObject(osFreemem, forKeyedSubscript: "__vaOSFreemem" as NSString)
        context.setObject(osCPUCount, forKeyedSubscript: "__vaOSCPUCount" as NSString)
    }

    // MARK: - CryptoKit Bindings

    private static func installCryptoBindings(on context: JSContext, session: JSSession) {
        let randomBytes: @convention(block) (Int) -> JSValue = { [weak context] size in
            guard let ctx = context else { return JSValue() }
            guard size >= 0 else {
                ctx.exception = JSValue(newErrorFromMessage: "RangeError: The value of \"size\" is out of range.", in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            var bytes = Data(count: size)
            if size > 0 {
                let status = bytes.withUnsafeMutableBytes { raw in
                    SecRandomCopyBytes(kSecRandomDefault, size, raw.baseAddress!)
                }
                if status != errSecSuccess {
                    ctx.exception = JSValue(newErrorFromMessage: "CryptoError: SecRandomCopyBytes failed (\(status))", in: ctx)
                    return JSValue(undefinedIn: ctx)
                }
            }
            return JSEventLoop.makeUint8Array(from: bytes, in: ctx)
        }

        let digestHash: @convention(block) (String, JSValue) -> JSValue = { [weak session, weak context] algo, dataVal in
            guard let ctx = context else { return JSValue() }
            let input = extractData(from: dataVal, in: ctx, wasmBridge: session?.wasmBridge)
            let normalized = algo.lowercased().replacingOccurrences(of: "-", with: "")
            let digestData: Data
            switch normalized {
            case "sha256":
                digestData = Data(SHA256.hash(data: input))
            case "sha384":
                digestData = Data(SHA384.hash(data: input))
            case "sha512":
                digestData = Data(SHA512.hash(data: input))
            case "sha1":
                digestData = Data(Insecure.SHA1.hash(data: input))
            case "md5":
                digestData = Data(Insecure.MD5.hash(data: input))
            default:
                ctx.exception = JSValue(newErrorFromMessage: "Error: Digest method not supported: \(algo)", in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            return JSEventLoop.makeUint8Array(from: digestData, in: ctx)
        }

        let digestHmac: @convention(block) (String, JSValue, JSValue) -> JSValue = { [weak session, weak context] algo, keyVal, dataVal in
            guard let ctx = context else { return JSValue() }
            let keyData = extractData(from: keyVal, in: ctx, wasmBridge: session?.wasmBridge)
            let input = extractData(from: dataVal, in: ctx, wasmBridge: session?.wasmBridge)
            let key = SymmetricKey(data: keyData)
            let normalized = algo.lowercased().replacingOccurrences(of: "-", with: "")
            let macData: Data
            switch normalized {
            case "sha256":
                macData = Data(HMAC<SHA256>.authenticationCode(for: input, using: key))
            case "sha384":
                macData = Data(HMAC<SHA384>.authenticationCode(for: input, using: key))
            case "sha512":
                macData = Data(HMAC<SHA512>.authenticationCode(for: input, using: key))
            case "sha1":
                macData = Data(HMAC<Insecure.SHA1>.authenticationCode(for: input, using: key))
            case "md5":
                macData = Data(HMAC<Insecure.MD5>.authenticationCode(for: input, using: key))
            default:
                ctx.exception = JSValue(newErrorFromMessage: "Error: HMAC algorithm not supported: \(algo)", in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            return JSEventLoop.makeUint8Array(from: macData, in: ctx)
        }

        let verifyHmac: @convention(block) (String, JSValue, JSValue, JSValue) -> Bool = { [weak session, weak context] algo, keyVal, sigVal, dataVal in
            guard let ctx = context else { return false }
            let keyData = extractData(from: keyVal, in: ctx, wasmBridge: session?.wasmBridge)
            let sigData = extractData(from: sigVal, in: ctx, wasmBridge: session?.wasmBridge)
            let input = extractData(from: dataVal, in: ctx, wasmBridge: session?.wasmBridge)
            let key = SymmetricKey(data: keyData)
            let normalized = algo.lowercased().replacingOccurrences(of: "-", with: "")
            switch normalized {
            case "sha256":
                return HMAC<SHA256>.isValidAuthenticationCode(sigData, authenticating: input, using: key)
            case "sha384":
                return HMAC<SHA384>.isValidAuthenticationCode(sigData, authenticating: input, using: key)
            case "sha512":
                return HMAC<SHA512>.isValidAuthenticationCode(sigData, authenticating: input, using: key)
            case "sha1":
                return HMAC<Insecure.SHA1>.isValidAuthenticationCode(sigData, authenticating: input, using: key)
            default:
                return false
            }
        }

        context.setObject(randomBytes, forKeyedSubscript: "__vaCryptoRandomBytes" as NSString)
        context.setObject(digestHash, forKeyedSubscript: "__vaCryptoDigest" as NSString)
        context.setObject(digestHmac, forKeyedSubscript: "__vaCryptoHmac" as NSString)
        context.setObject(verifyHmac, forKeyedSubscript: "__vaCryptoHmacVerify" as NSString)
    }

    private static func installModuleHelperBindings(on context: JSContext, session: JSSession) {
        let stripTSTypes: @convention(block) (String, JSValue) -> Any = { [weak session] code, optsVal in
            guard let session else { return code }
            var mode = "strip"
            if optsVal.isObject && !optsVal.isNull && !optsVal.isUndefined,
               let m = optsVal.objectForKeyedSubscript("mode")?.toString(), !m.isEmpty
            {
                mode = m
            }
            let filename = mode == "transform" ? "strip.ts" : "strip.mts"
            if !(session.moduleCompiler is NoOpJSModuleCompiler) {
                let out = session.moduleCompiler.transform(source: code, filename: filename, mode: .browserESM)
                if out.exitCode != 0 {
                    session.throwJSError(out.error ?? "SyntaxError: Failed to strip TypeScript types", code: "ERR_PARSE_ERROR")
                    return NSNull()
                }
                return out.code
            }
            return FallbackScriptTransformer.stripTypeScriptSyntax(code)
        }

        let findPkgJSON: @convention(block) (String, JSValue) -> Any = { [weak session] specifier, baseVal in
            guard let session else { return NSNull() }
            let baseRaw: String
            if baseVal.isString, let b = baseVal.toString(), !b.isEmpty {
                if b.hasPrefix("file://"), let url = URL(string: b) {
                    baseRaw = url.path
                } else {
                    baseRaw = b
                }
            } else {
                baseRaw = (session.cwd as NSString).appendingPathComponent("index.js")
            }

            let safeBase: String
            switch session.sandbox.resolvePath(baseRaw, relativeTo: session.cwd) {
            case let .success(p):
                safeBase = p
            case .failure:
                return NSNull()
            }

            var isDir: ObjCBool = false
            var dir = (FileManager.default.fileExists(atPath: safeBase, isDirectory: &isDir) && isDir.boolValue)
                ? safeBase
                : (safeBase as NSString).deletingLastPathComponent
            let root = session.sandbox.resolvedRoot

            if specifier.isEmpty || specifier == "." {
                while true {
                    let candidate = (dir as NSString).appendingPathComponent("package.json")
                    if FileManager.default.fileExists(atPath: candidate) {
                        return candidate
                    }
                    if dir == root || dir == "/" || dir.isEmpty { break }
                    let parent = (dir as NSString).deletingLastPathComponent
                    if parent == dir { break }
                    dir = parent
                }
                return NSNull()
            }

            if let loader = session.moduleLoader,
               let resolved = try? loader.resolveSpecifier(specifier, fromFile: safeBase)
            {
                var pkgDir = (resolved as NSString).deletingLastPathComponent
                while true {
                    let candidate = (pkgDir as NSString).appendingPathComponent("package.json")
                    if FileManager.default.fileExists(atPath: candidate) {
                        return candidate
                    }
                    if pkgDir == root || pkgDir == "/" || pkgDir.isEmpty { break }
                    let parent = (pkgDir as NSString).deletingLastPathComponent
                    if parent == pkgDir { break }
                    pkgDir = parent
                }
            }
            return NSNull()
        }

        context.setObject(stripTSTypes, forKeyedSubscript: "__vaStripTypeScriptTypes" as NSString)
        context.setObject(findPkgJSON, forKeyedSubscript: "__vaFindPackageJSON" as NSString)
    }

    // MARK: - SQLite3 Bindings

    private static func installSQLiteBindings(on context: JSContext, session: JSSession) {
        let sqliteOpenBlock: @convention(block) (String) -> Int = { [weak session] path in
            guard let session else { return -1 }
            let targetPath: String
            if path == ":memory:" || path.isEmpty {
                targetPath = ":memory:"
            } else {
                switch session.sandbox.resolvePath(path, relativeTo: session.cwd) {
                case let .success(safe):
                    let parent = (safe as NSString).deletingLastPathComponent
                    try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                    targetPath = safe
                case let .failure(err):
                    session.throwJS(err.localizedDescription)
                    return -1
                }
            }
            var dbPtr: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            let rc = sqlite3_open_v2(targetPath, &dbPtr, flags, nil)
            if rc != SQLITE_OK || dbPtr == nil {
                let msg = dbPtr.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite3_open failed (\(rc))"
                if let dbPtr { sqlite3_close_v2(dbPtr) }
                session.throwJS(msg)
                return -1
            }
            if let dbPtr {
                let authRC = sqlite3_set_authorizer(dbPtr, { _, action, _, arg2, _, _ -> Int32 in
                    switch action {
                    case SQLITE_ATTACH, SQLITE_DETACH:
                        return SQLITE_DENY
                    case SQLITE_FUNCTION:
                        if let arg2, Darwin.strcasecmp(arg2, "load_extension") == 0 {
                            return SQLITE_DENY
                        }
                        return SQLITE_OK
                    default:
                        return SQLITE_OK
                    }
                }, nil)
                if authRC != SQLITE_OK {
                    let msg = sqlite3_errmsg(dbPtr).map { String(cString: $0) } ?? "sqlite3_set_authorizer failed (\(authRC))"
                    sqlite3_close_v2(dbPtr)
                    session.throwJS(msg)
                    return -1
                }
            }
            let id = session.nextDBID
            session.nextDBID += 1
            session.databases[id] = SQLiteHandle(db: dbPtr)
            return id
        }

        let sqliteExecBlock: @convention(block) (Int, String) -> Bool = { [weak session] dbId, sql in
            guard let session else { return false }
            guard let db = session.databases[dbId]?.db else {
                session.throwJS("SQLite database is closed")
                return false
            }
            var errMsgPtr: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsgPtr)
            if rc != SQLITE_OK {
                let msg = errMsgPtr.map { String(cString: $0) } ?? "sqlite3_exec failed (\(rc))"
                if let errMsgPtr { sqlite3_free(errMsgPtr) }
                session.throwJS(msg)
                return false
            }
            return true
        }

        let sqliteQueryBlock: @convention(block) (Int, String, JSValue, Bool) -> Any = { [weak session, weak context] dbId, sql, paramsVal, asValues in
            guard let session, let ctx = context else { return NSNull() }
            guard let db = session.databases[dbId]?.db else {
                session.throwJS("SQLite database is closed")
                return NSNull()
            }
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                let msg = String(cString: sqlite3_errmsg(db))
                session.throwJS(msg)
                return NSNull()
            }
            defer { sqlite3_finalize(stmt) }

            if let bindErr = bindSQLiteParameters(stmt: stmt, paramsVal: paramsVal, in: ctx, wasmBridge: session.wasmBridge) {
                session.throwJS(bindErr)
                return NSNull()
            }

            let colCount = Int(sqlite3_column_count(stmt))
            if asValues {
                var rows: [[Any]] = []
                while true {
                    let stepRC = sqlite3_step(stmt)
                    if stepRC == SQLITE_ROW {
                        var row: [Any] = []
                        row.reserveCapacity(colCount)
                        for col in 0..<colCount {
                            row.append(columnValue(stmt: stmt, index: Int32(col)))
                        }
                        rows.append(row)
                    } else if stepRC == SQLITE_DONE {
                        break
                    } else {
                        session.throwJS(String(cString: sqlite3_errmsg(db)))
                        return NSNull()
                    }
                }
                return rows
            } else {
                var rows: [[String: Any]] = []
                while true {
                    let stepRC = sqlite3_step(stmt)
                    if stepRC == SQLITE_ROW {
                        var row: [String: Any] = [:]
                        for col in 0..<colCount {
                            let colIndex = Int32(col)
                            let colName = sqlite3_column_name(stmt, colIndex).map { String(cString: $0) } ?? "col\(col)"
                            row[colName] = columnValue(stmt: stmt, index: colIndex)
                        }
                        rows.append(row)
                    } else if stepRC == SQLITE_DONE {
                        break
                    } else {
                        session.throwJS(String(cString: sqlite3_errmsg(db)))
                        return NSNull()
                    }
                }
                return rows
            }
        }

        let sqliteRunBlock: @convention(block) (Int, String, JSValue) -> Any = { [weak session, weak context] dbId, sql, paramsVal in
            guard let session, let ctx = context else { return NSNull() }
            guard let db = session.databases[dbId]?.db else {
                session.throwJS("SQLite database is closed")
                return NSNull()
            }
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                session.throwJS(String(cString: sqlite3_errmsg(db)))
                return NSNull()
            }
            defer { sqlite3_finalize(stmt) }

            if let bindErr = bindSQLiteParameters(stmt: stmt, paramsVal: paramsVal, in: ctx, wasmBridge: session.wasmBridge) {
                session.throwJS(bindErr)
                return NSNull()
            }

            while true {
                let stepRC = sqlite3_step(stmt)
                if stepRC == SQLITE_ROW {
                    continue
                } else if stepRC == SQLITE_DONE {
                    break
                } else {
                    session.throwJS(String(cString: sqlite3_errmsg(db)))
                    return NSNull()
                }
            }
            return [
                "changes": Int(sqlite3_changes(db)),
                "lastInsertRowid": sqlite3_last_insert_rowid(db),
            ]
        }

        let sqliteInTransaction: @convention(block) (Int) -> Bool = { [weak session] dbId in
            guard let db = session?.databases[dbId]?.db else { return false }
            return sqlite3_get_autocommit(db) == 0
        }

        let sqliteCloseBlock: @convention(block) (Int) -> Void = { [weak session] dbId in
            session?.databases.removeValue(forKey: dbId)?.close()
        }

        context.setObject(sqliteOpenBlock, forKeyedSubscript: "__vaSQLiteOpen" as NSString)
        context.setObject(sqliteExecBlock, forKeyedSubscript: "__vaSQLiteExec" as NSString)
        context.setObject(sqliteQueryBlock, forKeyedSubscript: "__vaSQLiteQuery" as NSString)
        context.setObject(sqliteRunBlock, forKeyedSubscript: "__vaSQLiteRun" as NSString)
        context.setObject(sqliteInTransaction, forKeyedSubscript: "__vaSQLiteInTx" as NSString)
        context.setObject(sqliteCloseBlock, forKeyedSubscript: "__vaSQLiteClose" as NSString)
    }

    private static func columnValue(stmt: OpaquePointer, index colIndex: Int32) -> Any {
        switch sqlite3_column_type(stmt, colIndex) {
        case SQLITE_INTEGER:
            return sqlite3_column_int64(stmt, colIndex)
        case SQLITE_FLOAT:
            return sqlite3_column_double(stmt, colIndex)
        case SQLITE_TEXT:
            if let ptr = sqlite3_column_text(stmt, colIndex) {
                return String(cString: ptr)
            }
            return ""
        case SQLITE_BLOB:
            let bytesLen = Int(sqlite3_column_bytes(stmt, colIndex))
            if let ptr = sqlite3_column_blob(stmt, colIndex), bytesLen > 0 {
                return [UInt8](Data(bytes: ptr, count: bytesLen))
            }
            return [UInt8]()
        default:
            return NSNull()
        }
    }

    private static func bindSQLiteParameters(
        stmt: OpaquePointer,
        paramsVal: JSValue,
        in ctx: JSContext,
        wasmBridge: WebAssemblyBridge? = nil
    ) -> String? {
        if paramsVal.isNull || paramsVal.isUndefined {
            return nil
        }

        if paramsVal.isArray {
            let count = Int(paramsVal.objectForKeyedSubscript("length")?.toInt32() ?? 0)
            for idx in 0..<count {
                let bindIdx = Int32(idx + 1)
                let val = paramsVal.atIndex(idx) ?? JSValue(nullIn: ctx)!
                if let err = bindSingleJSValue(stmt: stmt, index: bindIdx, value: val, in: ctx, wasmBridge: wasmBridge) {
                    return err
                }
            }
            return nil
        }

        if paramsVal.isObject {
            let paramCount = sqlite3_bind_parameter_count(stmt)
            if paramCount <= 0 { return nil }
            for bindIdx in 1...paramCount {
                guard let cName = sqlite3_bind_parameter_name(stmt, bindIdx) else { continue }
                let rawName = String(cString: cName)
                var chosen: JSValue?
                if paramsVal.hasProperty(rawName) {
                    chosen = paramsVal.forProperty(rawName)
                } else if rawName.hasPrefix("$") || rawName.hasPrefix(":") || rawName.hasPrefix("@") {
                    let stripped = String(rawName.dropFirst())
                    if paramsVal.hasProperty(stripped) {
                        chosen = paramsVal.forProperty(stripped)
                    }
                }
                if let chosen {
                    if let err = bindSingleJSValue(stmt: stmt, index: bindIdx, value: chosen, in: ctx, wasmBridge: wasmBridge) {
                        return err
                    }
                }
            }
            return nil
        }

        return nil
    }

    private static func bindSingleJSValue(
        stmt: OpaquePointer,
        index bindIdx: Int32,
        value: JSValue,
        in ctx: JSContext,
        wasmBridge: WebAssemblyBridge? = nil
    ) -> String? {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let rc: Int32
        if value.isNull || value.isUndefined {
            rc = sqlite3_bind_null(stmt, bindIdx)
        } else if value.isBoolean {
            rc = sqlite3_bind_int64(stmt, bindIdx, value.toBool() ? 1 : 0)
        } else if value.isNumber {
            let num = value.toNumber()!
            if CFNumberIsFloatType(num) {
                rc = sqlite3_bind_double(stmt, bindIdx, num.doubleValue)
            } else {
                rc = sqlite3_bind_int64(stmt, bindIdx, num.int64Value)
            }
        } else if value.isString {
            let str = value.toString() ?? ""
            rc = sqlite3_bind_text(stmt, bindIdx, str, -1, transient)
        } else if let data = JSEventLoop.extractBytes(from: value, in: ctx, wasmBridge: wasmBridge) {
            if data.isEmpty {
                rc = sqlite3_bind_blob(stmt, bindIdx, nil, 0, transient)
            } else {
                rc = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, bindIdx, raw.baseAddress, Int32(data.count), transient)
                }
            }
        } else {
            let str = value.toString() ?? ""
            rc = sqlite3_bind_text(stmt, bindIdx, str, -1, transient)
        }

        if rc != SQLITE_OK {
            return "sqlite3_bind failed at index \(bindIdx) (code \(rc))"
        }
        return nil
    }

    // MARK: - Bun Globals & Glob Bindings

    private static func installBunBindings(on context: JSContext, session: JSSession) {
        let globMatch: @convention(block) (String, String) -> Bool = { pattern, candidate in
            GlobMatcher.matches(pattern: pattern, path: candidate)
        }

        let globScan: @convention(block) (String, String, Bool, Bool, Bool) -> Any = { [weak session] pattern, rawCwd, dot, onlyFiles, absolute in
            guard let session else { return [String]() }
            let targetCwd = rawCwd.isEmpty ? session.cwd : rawCwd
            let scanRoot: String
            switch session.sandbox.resolvePath(targetCwd, relativeTo: session.cwd) {
            case let .success(safe):
                scanRoot = safe
            case let .failure(err):
                session.throwJS(err.localizedDescription)
                return [String]()
            }

            let fm = FileManager.default
            guard let enumerator = fm.enumerator(atPath: scanRoot) else {
                return [String]()
            }

            let patternAllowsDot = dot || pattern.hasPrefix(".") || pattern.contains("/.")
            var matches: [String] = []
            while let rel = enumerator.nextObject() as? String {
                let normalizedRel = rel.replacingOccurrences(of: "\\", with: "/")
                let segments = normalizedRel.split(separator: "/")
                if !patternAllowsDot && segments.contains(where: { $0.hasPrefix(".") }) {
                    continue
                }
                let fullPath = (scanRoot as NSString).appendingPathComponent(normalizedRel)
                if case .failure = session.sandbox.resolvePath(fullPath, relativeTo: session.cwd) {
                    continue
                }
                var isDir: ObjCBool = false
                let exists = fm.fileExists(atPath: fullPath, isDirectory: &isDir)
                guard exists else { continue }
                if onlyFiles && isDir.boolValue {
                    continue
                }
                if GlobMatcher.matches(pattern: pattern, path: normalizedRel) {
                    matches.append(absolute ? fullPath : normalizedRel)
                }
            }
            return matches.sorted()
        }

        let bunHash: @convention(block) (JSValue) -> Double = { [weak session, weak context] input in
            guard let ctx = context else { return 0 }
            let data = extractData(from: input, in: ctx, wasmBridge: session?.wasmBridge)
            // FNV-1a 53-bit safe integer hash (deterministic and fast)
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in data {
                hash ^= UInt64(byte)
                hash = hash &* 1_099_511_628_211
            }
            return Double(hash & 0x001F_FFFF_FFFF_FFFF)
        }

        let registerServe: @convention(block) (UInt16, String, JSValue) -> Any = { [weak session] port, hostname, fetchFn in
            guard let session else { return NSNull() }
            final class PortBox: @unchecked Sendable {
                private let lock = NSLock()
                var port: UInt16
                init(_ port: UInt16) { self.port = port }
                func set(_ value: UInt16) { lock.withLock { port = value } }
                func get() -> UInt16 { lock.withLock { port } }
            }

            let effectiveHost = hostname.isEmpty ? "127.0.0.1" : hostname
            let id = session.nextServeID
            session.nextServeID += 1
            session.serveHandlers[id] = fetchFn
            let initialPort = port == 0 ? UInt16(3000) : port
            let portBox = PortBox(initialPort)
            session.serveEndpoints[id] = (effectiveHost, initialPort)
            if session.onServeRequest != nil {
                session.eventLoop.setActiveServeCountOnWorkerThread(session.serveHandlers.count)
            }

            let registration = BunServeRegistration(
                serverID: id,
                port: port,
                hostname: effectiveHost,
                cwd: session.cwd,
                dispatchRequest: { [weak session] request in
                    session?.dispatchServeRequest(serverID: id, request: request)
                },
                stopSession: { [weak session] in
                    session?.stopServeServer(serverID: id)
                },
                setBoundPort: { boundPort in
                    portBox.set(boundPort)
                }
            )
            if let bridgeErr = session.onServeRequest?(registration) {
                session.serveHandlers.removeValue(forKey: id)
                session.serveEndpoints.removeValue(forKey: id)
                if session.onServeRequest != nil {
                    session.eventLoop.setActiveServeCountOnWorkerThread(session.serveHandlers.count)
                }
                session.throwJS(bridgeErr)
                return NSNull()
            }

            let resolvedPort = portBox.get()
            session.serveEndpoints[id] = (effectiveHost, resolvedPort)
            return [
                "id": id,
                "port": Int(resolvedPort),
                "hostname": effectiveHost,
                "url": "http://\(effectiveHost):\(resolvedPort)/",
                "bridgeAttached": session.onServeRequest != nil,
            ]
        }

        let updateServe: @convention(block) (Int, JSValue) -> Void = { [weak session] id, fetchFn in
            guard let session else { return }
            if session.serveHandlers[id] != nil {
                session.serveHandlers[id] = fetchFn
            }
        }

        let unregisterServe: @convention(block) (Int) -> Void = { [weak session] id in
            guard let session else { return }
            let removed = session.serveHandlers.removeValue(forKey: id) != nil
            session.serveEndpoints.removeValue(forKey: id)
            if session.onServeRequest != nil {
                session.eventLoop.setActiveServeCountOnWorkerThread(session.serveHandlers.count)
            }
            if removed {
                session.onServeStop?(id)
            }
        }

        let serveComplete: @convention(block) (Int, Int, String, JSValue, JSValue) -> Void = { [weak session, weak context] reqID, status, headersJSON, textVal, bytesVal in
            guard let session else { return }
            var bodyBytes: Data?
            if let ctx = context, !bytesVal.isNull && !bytesVal.isUndefined {
                bodyBytes = JSEventLoop.extractBytes(from: bytesVal, in: ctx, wasmBridge: session.wasmBridge)
            }
            let textBody: String? = (!textVal.isNull && !textVal.isUndefined) ? textVal.toString() : nil
            session.completeServeRequest(
                reqID: reqID,
                status: status,
                headersJSON: headersJSON,
                textBody: textBody,
                bodyBytes: bodyBytes
            )
        }

        context.setObject(globMatch, forKeyedSubscript: "__vaGlobMatch" as NSString)
        context.setObject(globScan, forKeyedSubscript: "__vaGlobScan" as NSString)
        context.setObject(bunHash, forKeyedSubscript: "__vaBunHash" as NSString)
        context.setObject(registerServe, forKeyedSubscript: "__vaRegisterServe" as NSString)
        context.setObject(updateServe, forKeyedSubscript: "__vaUpdateServe" as NSString)
        context.setObject(unregisterServe, forKeyedSubscript: "__vaUnregisterServe" as NSString)
        context.setObject(serveComplete, forKeyedSubscript: "__vaServeComplete" as NSString)
    }

    private static func extractData(
        from val: JSValue,
        in ctx: JSContext,
        wasmBridge: WebAssemblyBridge? = nil
    ) -> Data {
        if val.isString {
            return Data((val.toString() ?? "").utf8)
        }
        if let bytes = JSEventLoop.extractBytes(from: val, in: ctx, wasmBridge: wasmBridge) {
            return bytes
        }
        return Data((val.toString() ?? "").utf8)
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let str = String(data: data, encoding: .utf8),
              str.count >= 2
        else { return nil }
        return String(str.dropFirst().dropLast())
    }

    // MARK: - Built-in Node & Bun JS Library

    private static let builtinsJS = """
    // ---- Buffer ----
    var Buffer = (function() {
        function BufferImpl(arg, encodingOrOffset, length) {
            if (typeof arg === "number") {
                return BufferImpl.alloc(arg);
            }
            return BufferImpl.from(arg, encodingOrOffset, length);
        }

        function attachBufferMethods(u8) {
            Object.setPrototypeOf(u8, BufferImpl.prototype);
            return u8;
        }

        BufferImpl.prototype = Object.create(Uint8Array.prototype);
        BufferImpl.prototype.constructor = BufferImpl;

        BufferImpl.isBuffer = function(obj) {
            return obj instanceof BufferImpl || (obj instanceof Uint8Array && obj._isVABuffer === true);
        };

        BufferImpl.byteLength = function(str, encoding) {
            if (str instanceof Uint8Array || str instanceof ArrayBuffer) return str.byteLength;
            var enc = (encoding || "utf8").toLowerCase();
            if (enc === "hex") return Math.floor(String(str).length / 2);
            if (enc === "base64" || enc === "base64url") {
                var clean = String(str).replace(/[^A-Za-z0-9+/=_-]/g, "");
                var pad = clean.endsWith("==") ? 2 : (clean.endsWith("=") ? 1 : 0);
                return Math.floor((clean.length * 3) / 4) - pad;
            }
            if (enc === "latin1" || enc === "binary" || enc === "ascii") return String(str).length;
            return __vaUTF8Encode(String(str)).length;
        };

        BufferImpl.alloc = function(size, fill) {
            var buf = new Uint8Array(Math.max(0, Number(size) || 0));
            if (fill !== undefined) {
                var f = typeof fill === "number" ? (fill & 0xff) : 0;
                buf.fill(f);
            }
            buf._isVABuffer = true;
            return attachBufferMethods(buf);
        };

        BufferImpl.allocUnsafe = function(size) {
            return BufferImpl.alloc(size);
        };

        BufferImpl.from = function(value, encodingOrOffset, length) {
            var out;
            if (typeof value === "string") {
                var enc = (encodingOrOffset || "utf8").toLowerCase();
                if (enc === "hex") {
                    var cleanHex = value.replace(/\\s+/g, "");
                    var arr = new Uint8Array(Math.floor(cleanHex.length / 2));
                    for (var i = 0; i < arr.length; i++) {
                        arr[i] = parseInt(cleanHex.substr(i * 2, 2), 16) || 0;
                    }
                    out = arr;
                } else if (enc === "base64" || enc === "base64url") {
                    var norm = value.replace(/-/g, "+").replace(/_/g, "/");
                    while (norm.length % 4 !== 0) norm += "=";
                    var bin = __vaBase64Decode(norm);
                    var bArr = new Uint8Array(bin.length);
                    for (var j = 0; j < bin.length; j++) bArr[j] = bin.charCodeAt(j) & 0xff;
                    out = bArr;
                } else if (enc === "latin1" || enc === "binary" || enc === "ascii") {
                    var lArr = new Uint8Array(value.length);
                    for (var k = 0; k < value.length; k++) lArr[k] = value.charCodeAt(k) & 0xff;
                    out = lArr;
                } else {
                    out = __vaUTF8Encode(value);
                }
            } else if (value instanceof ArrayBuffer) {
                var off = Number(encodingOrOffset) || 0;
                var len = length !== undefined ? Number(length) : (value.byteLength - off);
                out = new Uint8Array(value, off, len);
            } else if (ArrayBuffer.isView(value)) {
                out = new Uint8Array(value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength));
            } else if (Array.isArray(value)) {
                out = new Uint8Array(value);
            } else {
                throw new TypeError("The first argument must be one of type string, Buffer, ArrayBuffer, Array, or Array-like Object.");
            }
            out._isVABuffer = true;
            return attachBufferMethods(out);
        };

        BufferImpl.concat = function(list, totalLength) {
            var total = 0;
            if (totalLength !== undefined) {
                total = Number(totalLength) || 0;
            } else {
                for (var i = 0; i < list.length; i++) total += list[i].length;
            }
            var res = BufferImpl.alloc(total);
            var offset = 0;
            for (var j = 0; j < list.length && offset < total; j++) {
                var item = list[j];
                var copyLen = Math.min(item.length, total - offset);
                res.set(item.subarray(0, copyLen), offset);
                offset += copyLen;
            }
            return res;
        };

        BufferImpl.prototype.toString = function(encoding, start, end) {
            var s = start !== undefined ? Math.max(0, start) : 0;
            var e = end !== undefined ? Math.min(this.length, end) : this.length;
            var view = (s === 0 && e === this.length) ? this : this.subarray(s, e);
            var enc = (encoding || "utf8").toLowerCase();
            if (enc === "hex") {
                var hex = "";
                for (var i = 0; i < view.length; i++) {
                    var h = view[i].toString(16);
                    hex += h.length === 1 ? ("0" + h) : h;
                }
                return hex;
            }
            if (enc === "base64" || enc === "base64url") {
                var bin = "";
                for (var j = 0; j < view.length; j++) bin += String.fromCharCode(view[j]);
                var b64 = __vaBase64Encode(bin);
                if (enc === "base64url") return b64.replace(/\\+/g, "-").replace(/\\//g, "_").replace(/=+$/, "");
                return b64;
            }
            if (enc === "latin1" || enc === "binary" || enc === "ascii") {
                var out = "";
                for (var k = 0; k < view.length; k++) out += String.fromCharCode(view[k]);
                return out;
            }
            return __vaUTF8Decode(view);
        };

        BufferImpl.prototype.subarray = function(start, end) {
            var view = Uint8Array.prototype.subarray.call(this, start, end);
            view._isVABuffer = true;
            return attachBufferMethods(view);
        };

        BufferImpl.prototype.slice = function(start, end) {
            return this.subarray(start, end);
        };

        BufferImpl.prototype.equals = function(other) {
            if (!other || this.length !== other.length) return false;
            for (var i = 0; i < this.length; i++) if (this[i] !== other[i]) return false;
            return true;
        };

        BufferImpl.prototype.copy = function(target, targetStart, sourceStart, sourceEnd) {
            var ts = targetStart || 0;
            var ss = sourceStart || 0;
            var se = sourceEnd !== undefined ? sourceEnd : this.length;
            var count = Math.min(se - ss, target.length - ts);
            if (count <= 0) return 0;
            target.set(this.subarray(ss, ss + count), ts);
            return count;
        };

        BufferImpl.prototype.write = function(str, offset, length, encoding) {
            var off = typeof offset === "number" ? offset : 0;
            var enc = typeof offset === "string" ? offset : (typeof length === "string" ? length : encoding);
            var encoded = BufferImpl.from(str, enc);
            var maxLen = typeof length === "number" ? Math.min(length, this.length - off) : (this.length - off);
            var count = Math.max(0, Math.min(encoded.length, maxLen));
            this.set(encoded.subarray(0, count), off);
            return count;
        };

        BufferImpl.prototype.toJSON = function() {
            return { type: "Buffer", data: Array.prototype.slice.call(this) };
        };

        return BufferImpl;
    })();

    // ---- Process ----
    var process = {
        env: __vaEnv,
        cwd: function() { return __vaGetCwd(); },
        chdir: function(dir) { __vaChdir(String(dir)); },
        argv: __vaArgv,
        platform: "ios",
        arch: "arm64",
        version: "v26.0.0",
        versions: { node: "26.0.0", bun: "1.5.0", v8: "0.0.0" },
        pid: __vaPid,
        exit: function(code) { __vaProcessExit(code === undefined ? 0 : (code | 0)); },
        nextTick: function(fn) {
            var args = Array.prototype.slice.call(arguments, 1);
            queueMicrotask(function() { fn.apply(undefined, args); });
        },
        stdout: {
            write: function(chunk) { __vaRawStdout(String(chunk)); return true; }
        },
        stderr: {
            write: function(chunk) { __vaRawStderr(String(chunk)); return true; }
        },
        hrtime: (function() {
            function hrtime(prev) {
                var ns = __vaNanoseconds();
                var sec = Math.floor(ns / 1e9);
                var rem = Math.floor(ns - sec * 1e9);
                if (Array.isArray(prev)) {
                    var dSec = sec - prev[0];
                    var dRem = rem - prev[1];
                    if (dRem < 0) { dSec -= 1; dRem += 1e9; }
                    return [dSec, dRem];
                }
                return [sec, rem];
            }
            hrtime.bigint = function() {
                return BigInt(Math.floor(__vaNanoseconds()));
            };
            return hrtime;
        })()
    };

    // ---- Path (POSIX) ----
    var __vaPathModule = (function() {
        function normalizeParts(parts, allowAboveRoot) {
            var res = [];
            for (var i = 0; i < parts.length; i++) {
                var p = parts[i];
                if (!p || p === ".") continue;
                if (p === "..") {
                    if (res.length > 0 && res[res.length - 1] !== "..") res.pop();
                    else if (allowAboveRoot) res.push("..");
                } else {
                    res.push(p);
                }
            }
            return res;
        }
        function normalize(path) {
            if (typeof path !== "string") throw new TypeError("Path must be a string");
            if (path.length === 0) return ".";
            var isAbs = path.charCodeAt(0) === 47;
            var trailingSlash = path.charCodeAt(path.length - 1) === 47;
            var parts = normalizeParts(path.split("/"), !isAbs);
            var out = parts.join("/");
            if (!out && !isAbs) out = ".";
            if (out && trailingSlash && out !== ".") out += "/";
            return (isAbs ? "/" : "") + out;
        }
        function join() {
            var joined = "";
            for (var i = 0; i < arguments.length; i++) {
                var arg = arguments[i];
                if (typeof arg !== "string") throw new TypeError("Path must be a string");
                if (arg.length > 0) joined = joined.length === 0 ? arg : (joined + "/" + arg);
            }
            return joined.length === 0 ? "." : normalize(joined);
        }
        function resolve() {
            var resolved = "";
            var resolvedAbs = false;
            for (var i = arguments.length - 1; i >= -1 && !resolvedAbs; i--) {
                var path = i >= 0 ? arguments[i] : process.cwd();
                if (typeof path !== "string") throw new TypeError("Path must be a string");
                if (path.length === 0) continue;
                resolved = path + "/" + resolved;
                resolvedAbs = path.charCodeAt(0) === 47;
            }
            var parts = normalizeParts(resolved.split("/"), !resolvedAbs);
            var out = parts.join("/");
            return (resolvedAbs ? "/" : "") + out || (resolvedAbs ? "/" : ".");
        }
        function isAbsolute(path) {
            return typeof path === "string" && path.length > 0 && path.charCodeAt(0) === 47;
        }
        function dirname(path) {
            if (typeof path !== "string" || path.length === 0) return ".";
            var hasRoot = path.charCodeAt(0) === 47;
            var end = path.length;
            while (end > 1 && path.charCodeAt(end - 1) === 47) end--;
            var idx = path.lastIndexOf("/", end - 1);
            if (idx === -1) return hasRoot ? "/" : ".";
            if (idx === 0) return "/";
            var out = path.slice(0, idx);
            while (out.length > 1 && out.charCodeAt(out.length - 1) === 47) out = out.slice(0, -1);
            return out;
        }
        function basename(path, ext) {
            if (typeof path !== "string" || path.length === 0) return "";
            var end = path.length;
            while (end > 1 && path.charCodeAt(end - 1) === 47) end--;
            if (end === 1 && path.charCodeAt(0) === 47) return "";
            var start = path.lastIndexOf("/", end - 1) + 1;
            var base = path.slice(start, end);
            if (ext && base.length > ext.length && base.endsWith(ext)) {
                return base.slice(0, base.length - ext.length);
            }
            return base;
        }
        function extname(path) {
            var base = basename(path);
            if (!base || base === "." || base === "..") return "";
            var dot = base.lastIndexOf(".");
            if (dot <= 0) return "";
            return base.slice(dot);
        }
        function relative(from, to) {
            var fromAbs = resolve(from);
            var toAbs = resolve(to);
            if (fromAbs === toAbs) return "";
            var fromParts = fromAbs.split("/").filter(Boolean);
            var toParts = toAbs.split("/").filter(Boolean);
            var len = Math.min(fromParts.length, toParts.length);
            var same = 0;
            while (same < len && fromParts[same] === toParts[same]) same++;
            var out = [];
            for (var i = same; i < fromParts.length; i++) out.push("..");
            for (var j = same; j < toParts.length; j++) out.push(toParts[j]);
            return out.join("/");
        }
        function parse(path) {
            var root = isAbsolute(path) ? "/" : "";
            var dir = dirname(path);
            if (dir === "." && !path.startsWith(".")) dir = "";
            var base = basename(path);
            var ext = extname(path);
            var name = ext ? base.slice(0, base.length - ext.length) : base;
            return { root: root, dir: dir, base: base, ext: ext, name: name };
        }
        function format(obj) {
            var dir = obj.dir || obj.root || "";
            var base = obj.base || ((obj.name || "") + (obj.ext || ""));
            if (!dir) return base;
            return dir === obj.root ? (dir + base) : (dir + "/" + base);
        }
        var posix = {
            sep: "/",
            delimiter: ":",
            normalize: normalize,
            join: join,
            resolve: resolve,
            isAbsolute: isAbsolute,
            dirname: dirname,
            basename: basename,
            extname: extname,
            relative: relative,
            parse: parse,
            format: format
        };
        posix.posix = posix;
        posix.default = posix;
        return posix;
    })();

    // ---- FS ----
    function __vaMakeDirent(raw) {
        return {
            name: raw.name,
            isFile: function() { return Boolean(raw._isFile); },
            isDirectory: function() { return Boolean(raw._isDirectory); },
            isSymbolicLink: function() { return Boolean(raw._isSymbolicLink); },
            isBlockDevice: function() { return false; },
            isCharacterDevice: function() { return false; },
            isFIFO: function() { return false; },
            isSocket: function() { return false; }
        };
    }
    function __vaMakeStats(raw) {
        return {
            size: raw.size,
            mode: raw.mode,
            mtimeMs: raw.mtimeMs,
            mtime: new Date(raw.mtimeMs),
            birthtimeMs: raw.birthtimeMs,
            birthtime: new Date(raw.birthtimeMs),
            isFile: function() { return Boolean(raw._isFile); },
            isDirectory: function() { return Boolean(raw._isDirectory); },
            isSymbolicLink: function() { return Boolean(raw._isSymbolicLink); }
        };
    }
    var __vaOpenFDs = Object.create(null);
    var __vaNextFD = 10;
    var __vaFSConstants = {
        F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1,
        O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2,
        O_CREAT: 64, O_EXCL: 128, O_TRUNC: 512, O_APPEND: 1024
    };
    function __vaAttachFSErrorCode(err, fallback) {
        if (!err || typeof err !== "object") return err;
        if (!err.code) {
            var msg = String(err.message || err);
            if (/^sandbox error:/i.test(msg)) {
                err.code = "EACCES";
            } else {
                var m = msg.match(/^(ENOENT|EACCES|EEXIST|EBADF|EISDIR|ENOTDIR|ENOTEMPTY|EPERM|EIO)\\b/);
                err.code = m ? m[1] : (fallback || "EIO");
            }
        }
        return err;
    }
    function __vaMakeFSError(code, msg) {
        var e = new Error(code + ": " + msg);
        e.code = code;
        return e;
    }
    function __vaParseOpenFlags(flags) {
        var f = flags === undefined || flags === null ? "r" : flags;
        var canRead = false, canWrite = false, create = false, exclusive = false, truncate = false, append = false;
        if (typeof f === "number") {
            var acc = f & 3;
            canRead = (acc === 0 || acc === 2);
            canWrite = (acc === 1 || acc === 2);
            create = Boolean(f & 64);
            exclusive = Boolean(f & 128);
            truncate = Boolean(f & 512);
            append = Boolean(f & 1024);
        } else {
            var s = String(f);
            if (s === "r" || s === "rs" || s === "sr") { canRead = true; }
            else if (s === "r+" || s === "rs+" || s === "sr+") { canRead = true; canWrite = true; }
            else if (s === "w") { canWrite = true; create = true; truncate = true; }
            else if (s === "w+") { canRead = true; canWrite = true; create = true; truncate = true; }
            else if (s === "wx" || s === "xw") { canWrite = true; create = true; exclusive = true; truncate = true; }
            else if (s === "wx+" || s === "xw+") { canRead = true; canWrite = true; create = true; exclusive = true; truncate = true; }
            else if (s === "a") { canWrite = true; create = true; append = true; }
            else if (s === "a+") { canRead = true; canWrite = true; create = true; append = true; }
            else if (s === "ax" || s === "xa") { canWrite = true; create = true; exclusive = true; append = true; }
            else if (s === "ax+" || s === "xa+") { canRead = true; canWrite = true; create = true; exclusive = true; append = true; }
            else { canRead = true; }
        }
        return { canRead: canRead, canWrite: canWrite, create: create, exclusive: exclusive, truncate: truncate, append: append };
    }
    function __vaNormalizeFSPath(p) {
        if (p instanceof URL || (p && typeof p === "object" && p.protocol === "file:" && typeof p.pathname === "string")) {
            return __vaURLModule.fileURLToPath(p);
        }
        if (typeof Buffer !== "undefined" && Buffer.isBuffer(p)) {
            return p.toString("utf8");
        }
        if (p instanceof Uint8Array) {
            return Buffer.from(p.buffer, p.byteOffset, p.byteLength).toString("utf8");
        }
        return String(p);
    }
    var __vaFSModule = {
        constants: __vaFSConstants,
        readFileSync: function(path, options) {
            var p = __vaNormalizeFSPath(path);
            try {
                var enc = typeof options === "string" ? options : (options && options.encoding);
                var bytes = __vaFSReadBytes(p);
                var buf = Buffer.from(bytes);
                if (enc) return buf.toString(enc);
                return buf;
            } catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        writeFileSync: function(path, data) {
            var p = __vaNormalizeFSPath(path);
            try { __vaFSWriteBytes(p, data, false); }
            catch (e) { throw __vaAttachFSErrorCode(e, "EIO"); }
        },
        appendFileSync: function(path, data) {
            var p = __vaNormalizeFSPath(path);
            try { __vaFSWriteBytes(p, data, true); }
            catch (e) { throw __vaAttachFSErrorCode(e, "EIO"); }
        },
        openSync: function(path, flags) {
            var p = __vaNormalizeFSPath(path);
            var mode = __vaParseOpenFlags(flags);
            try { __vaFSCheckPath(p, mode.canWrite); }
            catch (e) { throw __vaAttachFSErrorCode(e, "EACCES"); }
            var exists = __vaFileExists(p);
            if (mode.exclusive && exists) {
                throw __vaMakeFSError("EEXIST", "file already exists, open '" + p + "'");
            }
            if (!exists && !mode.create) {
                throw __vaMakeFSError("ENOENT", "no such file or directory, open '" + p + "'");
            }
            var initialBytes = new Uint8Array(0);
            if (exists && !mode.truncate) {
                try { initialBytes = new Uint8Array(__vaFSReadBytes(p)); }
                catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
            }
            var fd = __vaNextFD++;
            __vaOpenFDs[fd] = {
                path: p,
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
            var entry = __vaOpenFDs[fd];
            if (!entry) throw __vaMakeFSError("EBADF", "bad file descriptor");
            if (!entry.canWrite) throw __vaMakeFSError("EBADF", "file descriptor not open for writing");
            var srcBytes;
            var writePos;
            if (typeof data === "string") {
                srcBytes = new Uint8Array(Buffer.from(data, typeof lengthOrEncoding === "string" ? lengthOrEncoding : "utf8"));
                writePos = typeof offsetOrPosition === "number" ? offsetOrPosition : (entry.append ? entry.bytes.length : entry.pos);
            } else {
                var raw = data instanceof Uint8Array ? data : new Uint8Array(Buffer.from(data));
                var off = typeof offsetOrPosition === "number" ? offsetOrPosition : 0;
                var len = typeof lengthOrEncoding === "number" ? lengthOrEncoding : Math.max(0, raw.length - off);
                srcBytes = raw.subarray(off, off + len);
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
            __vaFSWriteBytes(entry.path, entry.bytes, false);
            entry.dirty = false;
            entry.flushed = true;
            return srcBytes.length;
        },
        readSync: function(fd, buffer, offset, length, position) {
            var entry = __vaOpenFDs[fd];
            if (!entry) throw __vaMakeFSError("EBADF", "bad file descriptor");
            if (!entry.canRead) throw __vaMakeFSError("EBADF", "file descriptor not open for reading");
            var bufOffset = typeof offset === "number" ? Math.max(0, offset) : 0;
            var maxLen = typeof length === "number" ? Math.max(0, length) : Math.max(0, buffer.length - bufOffset);
            var readPos = typeof position === "number" ? Math.max(0, position) : entry.pos;
            if (readPos >= entry.bytes.length || maxLen <= 0) return 0;
            var count = Math.min(maxLen, entry.bytes.length - readPos, Math.max(0, buffer.length - bufOffset));
            for (var i = 0; i < count; i++) {
                buffer[bufOffset + i] = entry.bytes[readPos + i];
            }
            if (typeof position !== "number") entry.pos = readPos + count;
            return count;
        },
        fstatSync: function(fd) {
            var entry = __vaOpenFDs[fd];
            if (!entry) throw __vaMakeFSError("EBADF", "bad file descriptor");
            if (entry.dirty) {
                __vaFSWriteBytes(entry.path, entry.bytes, false);
                entry.dirty = false;
                entry.flushed = true;
            }
            return __vaMakeStats(__vaFSStat(entry.path, true));
        },
        fsyncSync: function(fd) {
            var entry = __vaOpenFDs[fd];
            if (!entry) throw __vaMakeFSError("EBADF", "bad file descriptor");
            if (entry.dirty) {
                __vaFSWriteBytes(entry.path, entry.bytes, false);
                entry.dirty = false;
                entry.flushed = true;
            }
        },
        closeSync: function(fd) {
            var entry = __vaOpenFDs[fd];
            if (!entry) throw __vaMakeFSError("EBADF", "bad file descriptor");
            if (entry.canWrite && (entry.dirty || !entry.flushed)) {
                __vaFSWriteBytes(entry.path, entry.bytes, false);
                entry.dirty = false;
                entry.flushed = true;
            }
            delete __vaOpenFDs[fd];
        },
        existsSync: function(path) {
            return __vaFileExists(__vaNormalizeFSPath(path));
        },
        mkdirSync: function(path, options) {
            var p = __vaNormalizeFSPath(path);
            try {
                var recursive = typeof options === "boolean" ? options : Boolean(options && options.recursive);
                __vaFSMkdir(p, recursive);
            } catch (e) { throw __vaAttachFSErrorCode(e, "EIO"); }
        },
        rmSync: function(path, options) {
            var p = __vaNormalizeFSPath(path);
            try {
                var recursive = Boolean(options && options.recursive);
                var force = Boolean(options && options.force);
                __vaFSRm(p, recursive, force);
            } catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        rmdirSync: function(path, options) {
            var p = __vaNormalizeFSPath(path);
            try {
                var recursive = Boolean(options && options.recursive);
                __vaFSRmdir(p, recursive);
            } catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        unlinkSync: function(path) {
            var p = __vaNormalizeFSPath(path);
            try { __vaFSUnlink(p); }
            catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        readdirSync: function(path, options) {
            var p = __vaNormalizeFSPath(path);
            try {
                var withFileTypes = Boolean(options && options.withFileTypes);
                var recursive = Boolean(options && options.recursive);
                var raw = __vaFSReaddir(p, withFileTypes, recursive);
                if (withFileTypes && Array.isArray(raw)) {
                    return raw.map(__vaMakeDirent);
                }
                return raw;
            } catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        statSync: function(path) {
            var p = __vaNormalizeFSPath(path);
            try { return __vaMakeStats(__vaFSStat(p, true)); }
            catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        lstatSync: function(path) {
            var p = __vaNormalizeFSPath(path);
            try { return __vaMakeStats(__vaFSStat(p, false)); }
            catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        copyFileSync: function(src, dest) {
            var s = __vaNormalizeFSPath(src);
            var d = __vaNormalizeFSPath(dest);
            try { __vaFSCopy(s, d); }
            catch (e) { throw __vaAttachFSErrorCode(e, "EIO"); }
        },
        renameSync: function(oldPath, newPath) {
            var o = __vaNormalizeFSPath(oldPath);
            var n = __vaNormalizeFSPath(newPath);
            try { __vaFSRename(o, n); }
            catch (e) { throw __vaAttachFSErrorCode(e, "EIO"); }
        },
        realpathSync: function(path) {
            var p = __vaNormalizeFSPath(path);
            try { return __vaFSRealpath(p); }
            catch (e) { throw __vaAttachFSErrorCode(e, "ENOENT"); }
        },
        mkdtempSync: function(prefix, options) {
            var p = __vaNormalizeFSPath(prefix);
            try {
                var enc = typeof options === "string" ? options : (options && options.encoding);
                var created = __vaFSMkdtemp(p);
                if (enc === "buffer") return Buffer.from(created);
                return created;
            } catch (e) { throw __vaAttachFSErrorCode(e, "EIO"); }
        },
        mkdtemp: function(prefix, options, cb) {
            if (typeof options === "function") {
                cb = options;
                options = undefined;
            }
            queueMicrotask(function() {
                try {
                    var res = __vaFSModule.mkdtempSync(prefix, options);
                    if (typeof cb === "function") cb(null, res);
                } catch (e) {
                    if (typeof cb === "function") cb(e);
                }
            });
        }
    };
    var __vaFSPromisesModule = {
        readFile: function(path, options) { return new Promise(function(res, rej) { try { res(__vaFSModule.readFileSync(path, options)); } catch (e) { rej(e); } }); },
        writeFile: function(path, data) { return new Promise(function(res, rej) { try { __vaFSModule.writeFileSync(path, data); res(); } catch (e) { rej(e); } }); },
        appendFile: function(path, data) { return new Promise(function(res, rej) { try { __vaFSModule.appendFileSync(path, data); res(); } catch (e) { rej(e); } }); },
        mkdir: function(path, options) { return new Promise(function(res, rej) { try { __vaFSModule.mkdirSync(path, options); res(); } catch (e) { rej(e); } }); },
        mkdtemp: function(prefix, options) { return new Promise(function(res, rej) { try { res(__vaFSModule.mkdtempSync(prefix, options)); } catch (e) { rej(e); } }); },
        rm: function(path, options) { return new Promise(function(res, rej) { try { __vaFSModule.rmSync(path, options); res(); } catch (e) { rej(e); } }); },
        rmdir: function(path, options) { return new Promise(function(res, rej) { try { __vaFSModule.rmdirSync(path, options); res(); } catch (e) { rej(e); } }); },
        unlink: function(path) { return new Promise(function(res, rej) { try { __vaFSModule.unlinkSync(path); res(); } catch (e) { rej(e); } }); },
        readdir: function(path, options) { return new Promise(function(res, rej) { try { res(__vaFSModule.readdirSync(path, options)); } catch (e) { rej(e); } }); },
        stat: function(path) { return new Promise(function(res, rej) { try { res(__vaFSModule.statSync(path)); } catch (e) { rej(e); } }); },
        lstat: function(path) { return new Promise(function(res, rej) { try { res(__vaFSModule.lstatSync(path)); } catch (e) { rej(e); } }); },
        copyFile: function(src, dest) { return new Promise(function(res, rej) { try { __vaFSModule.copyFileSync(src, dest); res(); } catch (e) { rej(e); } }); },
        rename: function(o, n) { return new Promise(function(res, rej) { try { __vaFSModule.renameSync(o, n); res(); } catch (e) { rej(e); } }); },
        realpath: function(path) { return new Promise(function(res, rej) { try { res(__vaFSModule.realpathSync(path)); } catch (e) { rej(e); } }); },
        access: function(path) {
            return new Promise(function(res, rej) {
                if (__vaFSModule.existsSync(path)) res();
                else rej(__vaMakeFSError("ENOENT", "no such file or directory, access '" + path + "'"));
            });
        }
    };
    __vaFSModule.promises = __vaFSPromisesModule;
    __vaFSModule.default = __vaFSModule;
    __vaFSPromisesModule.default = __vaFSPromisesModule;

    // ---- URL ----
    var __vaURLModule = {
        URL: URL,
        URLSearchParams: URLSearchParams,
        fileURLToPath: function(input) {
            if (input && typeof input === "object" && !(input instanceof URL) && input.protocol === "file:" && typeof input.pathname === "string") {
                return decodeURIComponent(input.pathname);
            }
            var u = input instanceof URL ? input : new URL(String(input));
            if (u.protocol !== "file:") throw new TypeError("The URL must be of scheme file");
            return decodeURIComponent(u.pathname);
        },
        pathToFileURL: function(path) {
            var abs = __vaPathModule.resolve(String(path));
            return new URL("file://" + abs.split("/").map(encodeURIComponent).join("/"));
        }
    };
    __vaURLModule.default = __vaURLModule;

    // ---- Crypto ----
    function __vaHashObject(algo, keyBytes) {
        var chunks = [];
        var obj = {
            update: function(data, inputEncoding) {
                if (typeof data === "string") {
                    chunks.push(Buffer.from(data, inputEncoding || "utf8"));
                } else {
                    chunks.push(Buffer.from(data));
                }
                return obj;
            },
            digest: function(encoding) {
                var combined = Buffer.concat(chunks);
                var raw = keyBytes !== undefined
                    ? __vaCryptoHmac(algo, keyBytes, combined)
                    : __vaCryptoDigest(algo, combined);
                var buf = Buffer.from(raw);
                if (encoding) return buf.toString(encoding);
                return buf;
            }
        };
        return obj;
    }
    var __vaCryptoSubtle = {
        digest: function(algorithm, data) {
            var algoName = typeof algorithm === "string" ? algorithm : (algorithm && algorithm.name ? String(algorithm.name) : "");
            return new Promise(function(resolve, reject) {
                try {
                    var bytes = data instanceof Uint8Array ? data : (data instanceof ArrayBuffer ? new Uint8Array(data) : new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
                    var out = __vaCryptoDigest(algoName, bytes);
                    resolve(out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength));
                } catch (e) {
                    reject(e);
                }
            });
        },
        importKey: function(format, keyData, algorithm, extractable, keyUsages) {
            return new Promise(function(resolve, reject) {
                try {
                    if (String(format).toLowerCase() !== "raw") {
                        throw new DOMException("Only 'raw' key format is supported", "NotSupportedError");
                    }
                    var algoObj = typeof algorithm === "string" ? { name: algorithm } : Object.assign({}, algorithm);
                    var rawBytes = keyData instanceof Uint8Array
                        ? new Uint8Array(keyData)
                        : (keyData instanceof ArrayBuffer ? new Uint8Array(keyData.slice(0)) : new Uint8Array(keyData.buffer, keyData.byteOffset, keyData.byteLength));
                    resolve({
                        type: "secret",
                        extractable: Boolean(extractable),
                        algorithm: algoObj,
                        usages: Array.isArray(keyUsages) ? keyUsages.slice() : [],
                        _rawKey: rawBytes
                    });
                } catch (e) {
                    reject(e);
                }
            });
        },
        sign: function(algorithm, key, data) {
            return new Promise(function(resolve, reject) {
                try {
                    var algoName = typeof algorithm === "string" ? algorithm : (algorithm && algorithm.name ? String(algorithm.name) : "");
                    if (algoName.toUpperCase() !== "HMAC") {
                        throw new DOMException("Unsupported subtle.sign algorithm: " + algoName, "NotSupportedError");
                    }
                    var hashObj = key && key.algorithm && key.algorithm.hash;
                    var hashName = typeof hashObj === "string" ? hashObj : (hashObj && hashObj.name ? String(hashObj.name) : "SHA-256");
                    var bytes = data instanceof Uint8Array ? data : (data instanceof ArrayBuffer ? new Uint8Array(data) : new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
                    var mac = __vaCryptoHmac(hashName, key._rawKey, bytes);
                    resolve(mac.buffer.slice(mac.byteOffset, mac.byteOffset + mac.byteLength));
                } catch (e) {
                    reject(e);
                }
            });
        },
        verify: function(algorithm, key, signature, data) {
            return new Promise(function(resolve, reject) {
                try {
                    var algoName = typeof algorithm === "string" ? algorithm : (algorithm && algorithm.name ? String(algorithm.name) : "");
                    if (algoName.toUpperCase() !== "HMAC") {
                        throw new DOMException("Unsupported subtle.verify algorithm: " + algoName, "NotSupportedError");
                    }
                    var hashObj = key && key.algorithm && key.algorithm.hash;
                    var hashName = typeof hashObj === "string" ? hashObj : (hashObj && hashObj.name ? String(hashObj.name) : "SHA-256");
                    var sigBytes = signature instanceof Uint8Array ? signature : (signature instanceof ArrayBuffer ? new Uint8Array(signature) : new Uint8Array(signature.buffer, signature.byteOffset, signature.byteLength));
                    var dataBytes = data instanceof Uint8Array ? data : (data instanceof ArrayBuffer ? new Uint8Array(data) : new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
                    resolve(Boolean(__vaCryptoHmacVerify(hashName, key._rawKey, sigBytes, dataBytes)));
                } catch (e) {
                    reject(e);
                }
            });
        }
    };
    if (typeof globalThis.crypto === "object" && globalThis.crypto) {
        globalThis.crypto.subtle = __vaCryptoSubtle;
    }

    function __vaValidateRandomFillArgs(buffer, offset, size) {
        var ab, baseByteOffset, totalByteLength, elementSize;
        if (ArrayBuffer.isView(buffer)) {
            ab = buffer.buffer;
            baseByteOffset = buffer.byteOffset;
            totalByteLength = buffer.byteLength;
            elementSize = (typeof buffer.BYTES_PER_ELEMENT === "number" && buffer.BYTES_PER_ELEMENT > 0)
                ? buffer.BYTES_PER_ELEMENT
                : 1;
        } else if (buffer instanceof ArrayBuffer) {
            ab = buffer;
            baseByteOffset = 0;
            totalByteLength = buffer.byteLength;
            elementSize = 1;
        } else {
            throw new TypeError('The "buffer" argument must be an instance of ArrayBuffer or ArrayBufferView.');
        }

        var totalUnits = Math.floor(totalByteLength / elementSize);
        var startUnits;
        if (offset === undefined) {
            startUnits = 0;
        } else if (typeof offset !== "number") {
            throw new TypeError('The "offset" argument must be of type number.');
        } else if (!Number.isInteger(offset) || offset < 0 || offset > totalUnits) {
            throw new RangeError('The value of "offset" is out of range. It must be >= 0 && <= ' + totalUnits + '. Received ' + offset);
        } else {
            startUnits = offset;
        }

        var maxCount = totalUnits - startUnits;
        var countUnits;
        if (size === undefined) {
            countUnits = maxCount;
        } else if (typeof size !== "number") {
            throw new TypeError('The "size" argument must be of type number.');
        } else if (!Number.isInteger(size) || size < 0 || size > maxCount) {
            throw new RangeError('The value of "size" is out of range. It must be >= 0 && <= ' + maxCount + '. Received ' + size);
        } else {
            countUnits = size;
        }

        return {
            ab: ab,
            startByte: baseByteOffset + startUnits * elementSize,
            byteCount: countUnits * elementSize
        };
    }

    function __vaFillRandomBytes(ab, startByte, byteCount) {
        var pos = 0;
        while (pos < byteCount) {
            var chunk = Math.min(65536, byteCount - pos);
            __vaGetRandomValues(new Uint8Array(ab, startByte + pos, chunk));
            pos += chunk;
        }
    }

    var __vaCryptoModule = {
        randomUUID: function() { return __vaRandomUUID(); },
        randomBytes: function(size, callback) {
            if (callback !== undefined && typeof callback !== "function") {
                throw new TypeError('The "callback" argument must be of type function.');
            }
            if (typeof size !== "number") {
                throw new TypeError('The "size" argument must be of type number.');
            }
            if (!Number.isInteger(size) || size < 0 || size > 2147483647) {
                throw new RangeError('The value of "size" is out of range.');
            }
            var buf = Buffer.from(__vaCryptoRandomBytes(size));
            if (typeof callback === "function") {
                queueMicrotask(function() { callback(null, buf); });
                return;
            }
            return buf;
        },
        randomFillSync: function(buffer, offset, size) {
            var range = __vaValidateRandomFillArgs(buffer, offset, size);
            __vaFillRandomBytes(range.ab, range.startByte, range.byteCount);
            return buffer;
        },
        randomFill: function(buffer, offset, size, callback) {
            if (typeof offset === "function") {
                callback = offset;
                offset = undefined;
                size = undefined;
            } else if (typeof size === "function") {
                if (offset === undefined) {
                    throw new TypeError('The "offset" argument must be of type number.');
                }
                callback = size;
                size = undefined;
            }
            if (typeof callback !== "function") {
                throw new TypeError('The "cb" argument must be of type function.');
            }
            var range = __vaValidateRandomFillArgs(buffer, offset, size);
            queueMicrotask(function() {
                try {
                    __vaFillRandomBytes(range.ab, range.startByte, range.byteCount);
                } catch (err) {
                    callback(err);
                    return;
                }
                callback(null, buffer);
            });
        },
        getRandomValues: function(typedArray) { return __vaGetRandomValues(typedArray); },
        subtle: __vaCryptoSubtle,
        webcrypto: globalThis.crypto,
        createHash: function(algo) { return __vaHashObject(String(algo), undefined); },
        createHmac: function(algo, key) {
            var keyBuf = typeof key === "string" ? Buffer.from(key, "utf8") : Buffer.from(key);
            return __vaHashObject(String(algo), keyBuf);
        }
    };
    __vaCryptoModule.default = __vaCryptoModule;

    // ---- OS ----
    var __vaOSModule = {
        platform: function() { return "ios"; },
        arch: function() { return "arm64"; },
        hostname: function() { return "vibearbor"; },
        type: function() { return "Darwin"; },
        release: function() { return "26.0.0"; },
        endianness: function() { return "LE"; },
        tmpdir: function() { return __vaOSTmpdir(); },
        homedir: function() { return __vaSandboxRoot; },
        EOL: "\\n",
        cpus: function() {
            var count = __vaOSCPUCount();
            var arr = [];
            for (var i = 0; i < count; i++) arr.push({ model: "Apple Silicon", speed: 3000 });
            return arr;
        },
        totalmem: function() { return __vaOSTotalmem(); },
        freemem: function() { return __vaOSFreemem(); },
        constants: {
            signals: {
                SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5,
                SIGABRT: 6, SIGEMT: 7, SIGFPE: 8, SIGKILL: 9, SIGBUS: 10,
                SIGSEGV: 11, SIGSYS: 12, SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15,
                SIGURG: 16, SIGSTOP: 17, SIGTSTP: 18, SIGCONT: 19, SIGCHLD: 20,
                SIGTTIN: 21, SIGTTOU: 22, SIGIO: 23, SIGXCPU: 24, SIGXFSZ: 25,
                SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGINFO: 29,
                SIGUSR1: 30, SIGUSR2: 31
            },
            errno: {
                EPERM: 1, ENOENT: 2, ESRCH: 3, EINTR: 4, EIO: 5,
                EACCES: 13, EEXIST: 17, ENOTDIR: 20, EISDIR: 21, EINVAL: 22,
                ENOSPC: 28, EPIPE: 32, EAGAIN: 35, ECONNREFUSED: 61, ETIMEDOUT: 60
            }
        }
    };
    __vaOSModule.default = __vaOSModule;

    // ---- Events ----
    function EventEmitter() {
        this._events = Object.create(null);
    }
    EventEmitter.prototype.on = function(event, listener) {
        if (typeof listener !== "function") throw new TypeError("listener must be a function");
        if (!this._events[event]) this._events[event] = [];
        this._events[event].push(listener);
        return this;
    };
    EventEmitter.prototype.addListener = EventEmitter.prototype.on;
    EventEmitter.prototype.once = function(event, listener) {
        if (typeof listener !== "function") throw new TypeError("listener must be a function");
        var self = this;
        function wrapped() {
            self.off(event, wrapped);
            return listener.apply(self, arguments);
        }
        wrapped._original = listener;
        return this.on(event, wrapped);
    };
    EventEmitter.prototype.off = function(event, listener) {
        var list = this._events[event];
        if (!list) return this;
        this._events[event] = list.filter(function(fn) { return fn !== listener && fn._original !== listener; });
        return this;
    };
    EventEmitter.prototype.removeListener = EventEmitter.prototype.off;
    EventEmitter.prototype.removeAllListeners = function(event) {
        if (event === undefined) this._events = Object.create(null);
        else delete this._events[event];
        return this;
    };
    EventEmitter.prototype.emit = function(event) {
        var list = this._events[event];
        if (!list || list.length === 0) return false;
        var args = Array.prototype.slice.call(arguments, 1);
        var snapshot = list.slice();
        for (var i = 0; i < snapshot.length; i++) {
            snapshot[i].apply(this, args);
        }
        return true;
    };
    EventEmitter.prototype.listenerCount = function(event) {
        return this._events[event] ? this._events[event].length : 0;
    };
    EventEmitter.prototype.listeners = function(event) {
        return this._events[event] ? this._events[event].slice() : [];
    };
    EventEmitter.prototype.eventNames = function() {
        return Object.keys(this._events);
    };
    EventEmitter.EventEmitter = EventEmitter;
    EventEmitter.default = EventEmitter;

    // ---- Util ----
    var __vaUtilTypes = {
        isDate: function(v) { return v instanceof Date; },
        isRegExp: function(v) { return v instanceof RegExp; },
        isPromise: function(v) { return v instanceof Promise; },
        isUint8Array: function(v) { return v instanceof Uint8Array; },
        isArrayBuffer: function(v) { return v instanceof ArrayBuffer; },
        isArrayBufferView: function(v) { return ArrayBuffer.isView(v); },
        isTypedArray: function(v) { return ArrayBuffer.isView(v) && !(v instanceof DataView); },
        isDataView: function(v) { return v instanceof DataView; },
        isAnyArrayBuffer: function(v) { return v instanceof ArrayBuffer || (typeof SharedArrayBuffer !== "undefined" && v instanceof SharedArrayBuffer); },
        isMap: function(v) { return v instanceof Map; },
        isSet: function(v) { return v instanceof Set; },
        isWeakMap: function(v) { return v instanceof WeakMap; },
        isWeakSet: function(v) { return v instanceof WeakSet; },
        isNativeError: function(v) { return Error.isError ? Error.isError(v) : (v instanceof Error); },
        isAsyncFunction: function(v) { return typeof v === "function" && Object.prototype.toString.call(v) === "[object AsyncFunction]"; },
        isGeneratorFunction: function(v) { return typeof v === "function" && Object.prototype.toString.call(v) === "[object GeneratorFunction]"; },
        isBoxedPrimitive: function(v) { return v instanceof Number || v instanceof String || v instanceof Boolean || v instanceof Symbol; }
    };
    __vaUtilTypes.default = __vaUtilTypes;

    var __vaStyleCodes = {
        reset: [0, 0],
        bold: [1, 22], dim: [2, 22], italic: [3, 23], underline: [4, 24],
        inverse: [7, 27], hidden: [8, 28], strikethrough: [9, 29],
        black: [30, 39], red: [31, 39], green: [32, 39], yellow: [33, 39],
        blue: [34, 39], magenta: [35, 39], cyan: [36, 39], white: [37, 39],
        gray: [90, 39], grey: [90, 39],
        blackBright: [90, 39], redBright: [91, 39], greenBright: [92, 39],
        yellowBright: [93, 39], blueBright: [94, 39], magentaBright: [95, 39],
        cyanBright: [96, 39], whiteBright: [97, 39],
        bgBlack: [40, 49], bgRed: [41, 49], bgGreen: [42, 49], bgYellow: [43, 49],
        bgBlue: [44, 49], bgMagenta: [45, 49], bgCyan: [46, 49], bgWhite: [47, 49],
        bgGray: [100, 49], bgGrey: [100, 49]
    };

    function __vaStyleText(format, text, options) {
        if (typeof text !== "string") {
            throw new TypeError("The 'text' argument must be of type string");
        }
        if (options && options.validateStream === true && options.stream && options.stream.isTTY === false) {
            return text;
        }
        if (__vaEnv && (__vaEnv.NO_COLOR || __vaEnv.NODE_DISABLE_COLORS)) {
            return text;
        }
        var formats = Array.isArray(format) ? format : [format];
        var out = text;
        for (var i = formats.length - 1; i >= 0; i--) {
            var code = __vaStyleCodes[String(formats[i])];
            if (!code) {
                var err = new TypeError("Invalid style format: " + formats[i]);
                err.code = "ERR_INVALID_ARG_VALUE";
                throw err;
            }
            out = "\\u001b[" + code[0] + "m" + out + "\\u001b[" + code[1] + "m";
        }
        return out;
    }

    function __vaParseArgs(config) {
        config = config || {};
        var rawArgs = Array.isArray(config.args) ? config.args.map(String) : process.argv.slice(2);
        var options = config.options || Object.create(null);
        var strict = config.strict !== undefined ? Boolean(config.strict) : true;
        var allowPositionals = config.allowPositionals !== undefined ? Boolean(config.allowPositionals) : !strict;
        var allowNegative = Boolean(config.allowNegative);
        var returnTokens = Boolean(config.tokens);

        var values = Object.create(null);
        var positionals = [];
        var tokens = [];
        var shortToLong = Object.create(null);

        var optKeys = Object.keys(options);
        for (var k = 0; k < optKeys.length; k++) {
            var longName = optKeys[k];
            var def = options[longName] || {};
            if (def.short) shortToLong[String(def.short)] = longName;
            if (Object.prototype.hasOwnProperty.call(def, "default")) {
                values[longName] = Array.isArray(def.default) ? def.default.slice() : def.default;
            }
        }

        function setOptionValue(name, val) {
            var def = options[name];
            if (def && def.multiple) {
                if (!Array.isArray(values[name])) values[name] = [];
                values[name].push(val);
            } else {
                values[name] = val;
            }
        }

        function makeParseError(msg, code) {
            var e = new TypeError(msg);
            e.code = code;
            return e;
        }

        for (var i = 0; i < rawArgs.length; i++) {
            var arg = rawArgs[i];
            if (arg === "--") {
                if (returnTokens) tokens.push({ kind: "option-terminator", index: i });
                for (var r = i + 1; r < rawArgs.length; r++) {
                    if (!allowPositionals && strict) {
                        throw makeParseError("Unexpected argument '" + rawArgs[r] + "'. This command does not take positional arguments", "ERR_PARSE_ARGS_UNEXPECTED_POSITIONAL");
                    }
                    positionals.push(rawArgs[r]);
                    if (returnTokens) tokens.push({ kind: "positional", index: r, value: rawArgs[r] });
                }
                break;
            }

            if (arg.startsWith("--") && arg.length > 2) {
                var eqIdx = arg.indexOf("=");
                var rawOptName = eqIdx >= 0 ? arg.slice(2, eqIdx) : arg.slice(2);
                var inlineVal = eqIdx >= 0 ? arg.slice(eqIdx + 1) : undefined;
                var optName = rawOptName;
                var isNegated = false;

                if (!Object.prototype.hasOwnProperty.call(options, optName) && allowNegative && optName.startsWith("no-")) {
                    var posName = optName.slice(3);
                    if (Object.prototype.hasOwnProperty.call(options, posName) && options[posName].type === "boolean") {
                        optName = posName;
                        isNegated = true;
                    }
                }

                var optDef = options[optName];
                if (!optDef) {
                    if (strict) {
                        throw makeParseError("Unknown option '--" + rawOptName + "'", "ERR_PARSE_ARGS_UNKNOWN_OPTION");
                    }
                    if (inlineVal !== undefined) {
                        setOptionValue(optName, inlineVal);
                    } else {
                        setOptionValue(optName, true);
                    }
                    if (returnTokens) tokens.push({ kind: "option", index: i, name: optName, rawName: "--" + rawOptName, value: inlineVal, inlineValue: inlineVal !== undefined });
                    continue;
                }

                if (optDef.type === "string") {
                    var strVal = inlineVal;
                    if (strVal === undefined) {
                        if (i + 1 >= rawArgs.length) {
                            throw makeParseError("Option '--" + optName + " <value>' argument missing", "ERR_PARSE_ARGS_INVALID_OPTION_VALUE");
                        }
                        strVal = rawArgs[++i];
                    }
                    setOptionValue(optName, strVal);
                    if (returnTokens) tokens.push({ kind: "option", index: i, name: optName, rawName: "--" + rawOptName, value: strVal, inlineValue: inlineVal !== undefined });
                } else {
                    if (inlineVal !== undefined && strict) {
                        throw makeParseError("Option '--" + optName + "' does not take an argument", "ERR_PARSE_ARGS_INVALID_OPTION_VALUE");
                    }
                    var boolVal = !isNegated;
                    setOptionValue(optName, boolVal);
                    if (returnTokens) tokens.push({ kind: "option", index: i, name: optName, rawName: "--" + rawOptName, value: undefined, inlineValue: false });
                }
                continue;
            }

            if (arg.startsWith("-") && arg.length > 1) {
                var chars = arg.slice(1);
                for (var cIdx = 0; cIdx < chars.length; cIdx++) {
                    var shortCh = chars[cIdx];
                    var mappedLong = shortToLong[shortCh];
                    if (!mappedLong) {
                        if (strict) {
                            throw makeParseError("Unknown option '-" + shortCh + "'", "ERR_PARSE_ARGS_UNKNOWN_OPTION");
                        }
                        setOptionValue(shortCh, true);
                        if (returnTokens) tokens.push({ kind: "option", index: i, name: shortCh, rawName: "-" + shortCh, value: undefined, inlineValue: false });
                        continue;
                    }
                    var sDef = options[mappedLong];
                    if (sDef && sDef.type === "string") {
                        var sVal;
                        if (cIdx + 1 < chars.length) {
                            sVal = chars.slice(cIdx + 1);
                            cIdx = chars.length;
                        } else {
                            if (i + 1 >= rawArgs.length) {
                                throw makeParseError("Option '-" + shortCh + ", --" + mappedLong + " <value>' argument missing", "ERR_PARSE_ARGS_INVALID_OPTION_VALUE");
                            }
                            sVal = rawArgs[++i];
                        }
                        setOptionValue(mappedLong, sVal);
                        if (returnTokens) tokens.push({ kind: "option", index: i, name: mappedLong, rawName: "-" + shortCh, value: sVal, inlineValue: false });
                    } else {
                        setOptionValue(mappedLong, true);
                        if (returnTokens) tokens.push({ kind: "option", index: i, name: mappedLong, rawName: "-" + shortCh, value: undefined, inlineValue: false });
                    }
                }
                continue;
            }

            if (!allowPositionals && strict) {
                throw makeParseError("Unexpected argument '" + arg + "'. This command does not take positional arguments", "ERR_PARSE_ARGS_UNEXPECTED_POSITIONAL");
            }
            positionals.push(arg);
            if (returnTokens) tokens.push({ kind: "positional", index: i, value: arg });
        }

        var result = { values: values, positionals: positionals };
        if (returnTokens) result.tokens = tokens;
        return result;
    }

    var __vaUtilModule = {
        format: function(fmt) {
            var args = Array.prototype.slice.call(arguments);
            if (typeof fmt !== "string") return args.map(__vaFormatArg).join(" ");
            var idx = 1;
            var out = fmt.replace(/%([sdifj%])/g, function(m, spec) {
                if (spec === "%") return "%";
                if (idx >= args.length) return m;
                var v = args[idx++];
                if (spec === "s") return String(v);
                if (spec === "d" || spec === "i") return String(parseInt(v, 10));
                if (spec === "f") return String(parseFloat(v));
                if (spec === "j") { try { return JSON.stringify(v); } catch (_) { return "[Circular]"; } }
                return m;
            });
            for (; idx < args.length; idx++) out += " " + __vaFormatArg(args[idx]);
            return out;
        },
        inspect: function(v) { return __vaFormatArg(v); },
        promisify: function(fn) {
            return function() {
                var args = Array.prototype.slice.call(arguments);
                var self = this;
                return new Promise(function(resolve, reject) {
                    args.push(function(err, res) {
                        if (err) reject(err);
                        else resolve(res);
                    });
                    fn.apply(self, args);
                });
            };
        },
        callbackify: function(fn) {
            if (typeof fn !== "function") throw new TypeError("The 'original' argument must be of type Function");
            return function() {
                var args = Array.prototype.slice.call(arguments);
                var cb = args.pop();
                if (typeof cb !== "function") throw new TypeError("The last argument must be of type Function");
                Promise.resolve(fn.apply(this, args)).then(
                    function(val) { cb(null, val); },
                    function(err) { cb(err); }
                );
            };
        },
        deprecate: function(fn) { return fn; },
        stripVTControlCharacters: function(str) {
            return String(str).replace(/\\u001b\\[[0-9;?]*[ -/]*[@-~]/g, "");
        },
        parseArgs: __vaParseArgs,
        styleText: __vaStyleText,
        TextEncoder: TextEncoder,
        TextDecoder: TextDecoder,
        isDeepStrictEqual: function(a, b) { return __vaDeepStrictEqual(a, b); },
        types: __vaUtilTypes
    };
    __vaUtilModule.default = __vaUtilModule;

    // ---- Assert ----
    function __vaDeepEquals(a, b, strict) {
        if (Object.is(a, b)) return true;
        if (a === null || b === null || typeof a !== "object" || typeof b !== "object") return false;
        if (a instanceof Date && b instanceof Date) return a.getTime() === b.getTime();
        if (a instanceof RegExp && b instanceof RegExp) return a.source === b.source && a.flags === b.flags;
        if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) {
            if (strict && Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false;
            if (a.byteLength !== b.byteLength) return false;
            var ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
            var ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
            for (var x = 0; x < ua.length; x++) if (ua[x] !== ub[x]) return false;
            return true;
        }
        if (a instanceof Map && b instanceof Map) {
            if (a.size !== b.size) return false;
            var mOk = true;
            a.forEach(function(v, k) { if (!b.has(k) || !__vaDeepEquals(v, b.get(k), strict)) mOk = false; });
            return mOk;
        }
        if (a instanceof Set && b instanceof Set) {
            if (a.size !== b.size) return false;
            var sOk = true;
            a.forEach(function(v) { if (!b.has(v)) sOk = false; });
            return sOk;
        }
        if (Array.isArray(a) !== Array.isArray(b)) return false;
        if (strict && Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false;
        if (Array.isArray(a)) {
            if (a.length !== b.length) return false;
            for (var idx = 0; idx < a.length; idx++) {
                if (!__vaDeepEquals(a[idx], b[idx], strict)) return false;
            }
            return true;
        }
        var keysA = Object.keys(a).filter(function(k) { return strict || a[k] !== undefined; });
        var keysB = Object.keys(b).filter(function(k) { return strict || b[k] !== undefined; });
        if (keysA.length !== keysB.length) return false;
        for (var i = 0; i < keysA.length; i++) {
            var k = keysA[i];
            if (!Object.prototype.hasOwnProperty.call(b, k) || !__vaDeepEquals(a[k], b[k], strict)) return false;
        }
        return true;
    }
    function __vaDeepStrictEqual(a, b) {
        return __vaDeepEquals(a, b, true);
    }
    function __vaAssertionError(message) {
        var err = new Error(message);
        err.name = "AssertionError";
        return err;
    }
    function __vaAssert(value, message) {
        if (!value) throw __vaAssertionError(message || "The expression evaluated to a falsy value");
    }
    __vaAssert.ok = __vaAssert;
    __vaAssert.strictEqual = function(actual, expected, message) {
        if (!Object.is(actual, expected)) throw __vaAssertionError(message || ("Expected " + __vaFormatArg(actual) + " === " + __vaFormatArg(expected)));
    };
    __vaAssert.notStrictEqual = function(actual, expected, message) {
        if (Object.is(actual, expected)) throw __vaAssertionError(message || ("Expected values not to be strictly equal: " + __vaFormatArg(actual)));
    };
    __vaAssert.deepStrictEqual = function(actual, expected, message) {
        if (!__vaDeepStrictEqual(actual, expected)) throw __vaAssertionError(message || ("Expected " + __vaFormatArg(actual) + " deepStrictEqual " + __vaFormatArg(expected)));
    };
    __vaAssert.notDeepStrictEqual = function(actual, expected, message) {
        if (__vaDeepStrictEqual(actual, expected)) throw __vaAssertionError(message || "Expected values not to be deepStrictEqual");
    };
    __vaAssert.equal = function(actual, expected, message) {
        if (actual != expected) throw __vaAssertionError(message || ("Expected " + __vaFormatArg(actual) + " == " + __vaFormatArg(expected)));
    };
    __vaAssert.notEqual = function(actual, expected, message) {
        if (actual == expected) throw __vaAssertionError(message || ("Expected " + __vaFormatArg(actual) + " != " + __vaFormatArg(expected)));
    };
    __vaAssert.throws = function(fn, expected, message) {
        var threw = false;
        var caught;
        try { fn(); } catch (e) { threw = true; caught = e; }
        if (!threw) throw __vaAssertionError(message || "Missing expected exception");
        if (expected instanceof RegExp && !expected.test(caught && caught.message ? caught.message : String(caught))) {
            throw __vaAssertionError(message || ("Error did not match " + expected));
        } else if (typeof expected === "function" && !(caught instanceof expected)) {
            throw __vaAssertionError(message || "Error is not an instance of expected constructor");
        }
    };
    __vaAssert.doesNotThrow = function(fn, message) {
        try { fn(); } catch (e) { throw __vaAssertionError(message || ("Got unwanted exception: " + e)); }
    };
    __vaAssert.rejects = function(promiseOrFn, expected, message) {
        var p = typeof promiseOrFn === "function" ? promiseOrFn() : promiseOrFn;
        return Promise.resolve(p).then(
            function() { throw __vaAssertionError(message || "Missing expected rejection"); },
            function(err) {
                if (expected instanceof RegExp && !expected.test(err && err.message ? err.message : String(err))) {
                    throw __vaAssertionError(message || ("Rejection did not match " + expected));
                }
            }
        );
    };
    __vaAssert.match = function(str, regex, message) {
        if (!regex.test(String(str))) throw __vaAssertionError(message || ("Expected " + str + " to match " + regex));
    };
    __vaAssert.fail = function(message) {
        throw __vaAssertionError(message || "Failed");
    };
    __vaAssert.strict = __vaAssert;
    __vaAssert.default = __vaAssert;

    // ---- SQLite ----
    function __vaSQLiteNormalizeArgs(args) {
        if (args.length === 0) return [];
        if (args.length === 1) {
            var first = args[0];
            if (Array.isArray(first)) return first;
            if (first !== null && typeof first === "object" && !(first instanceof Uint8Array)) return first;
            return [first];
        }
        return Array.prototype.slice.call(args);
    }
    function SQLiteStatement(dbId, sql) {
        this._dbId = dbId;
        this._sql = sql;
    }
    SQLiteStatement.prototype.all = function() {
        return __vaSQLiteQuery(this._dbId, this._sql, __vaSQLiteNormalizeArgs(arguments), false);
    };
    SQLiteStatement.prototype.values = function() {
        return __vaSQLiteQuery(this._dbId, this._sql, __vaSQLiteNormalizeArgs(arguments), true);
    };
    SQLiteStatement.prototype.get = function() {
        var rows = this.all.apply(this, arguments);
        return (rows && rows.length > 0) ? rows[0] : null;
    };
    SQLiteStatement.prototype.run = function() {
        return __vaSQLiteRun(this._dbId, this._sql, __vaSQLiteNormalizeArgs(arguments));
    };
    SQLiteStatement.prototype.finalize = function() {};

    function SQLiteDatabase(path) {
        this._id = __vaSQLiteOpen(path || ":memory:");
        this._savepointCounter = 0;
    }
    SQLiteDatabase.prototype.exec = function(sql) {
        __vaSQLiteExec(this._id, sql);
        return this;
    };
    SQLiteDatabase.prototype.run = function(sql) {
        var params = Array.prototype.slice.call(arguments, 1);
        return __vaSQLiteRun(this._id, sql, __vaSQLiteNormalizeArgs(params));
    };
    SQLiteDatabase.prototype.query = function(sql) {
        return new SQLiteStatement(this._id, sql);
    };
    SQLiteDatabase.prototype.prepare = function(sql) {
        return new SQLiteStatement(this._id, sql);
    };
    SQLiteDatabase.prototype.transaction = function(fn) {
        if (typeof fn !== "function") throw new TypeError("transaction requires a function");
        var db = this;
        function runWithMode(mode, args) {
            var nested = __vaSQLiteInTx(db._id);
            if (nested) {
                var sp = "va_sp_" + (++db._savepointCounter);
                __vaSQLiteExec(db._id, "SAVEPOINT " + sp);
                try {
                    var res = fn.apply(undefined, args);
                    __vaSQLiteExec(db._id, "RELEASE SAVEPOINT " + sp);
                    return res;
                } catch (err) {
                    try { __vaSQLiteExec(db._id, "ROLLBACK TO SAVEPOINT " + sp); } catch (_) {}
                    try { __vaSQLiteExec(db._id, "RELEASE SAVEPOINT " + sp); } catch (_) {}
                    throw err;
                }
            } else {
                var beginSQL = mode ? ("BEGIN " + mode) : "BEGIN";
                __vaSQLiteExec(db._id, beginSQL);
                try {
                    var out = fn.apply(undefined, args);
                    __vaSQLiteExec(db._id, "COMMIT");
                    return out;
                } catch (err) {
                    try { __vaSQLiteExec(db._id, "ROLLBACK"); } catch (_) {}
                    throw err;
                }
            }
        }
        function wrapper() {
            return runWithMode(null, arguments);
        }
        wrapper.deferred = function() { return runWithMode("DEFERRED", arguments); };
        wrapper.immediate = function() { return runWithMode("IMMEDIATE", arguments); };
        wrapper.exclusive = function() { return runWithMode("EXCLUSIVE", arguments); };
        return wrapper;
    };
    SQLiteDatabase.prototype.close = function() {
        if (this._id >= 0) {
            __vaSQLiteClose(this._id);
            this._id = -1;
        }
    };

    // ---- Bun Global ----
    function __vaBunGlob(pattern) {
        if (!(this instanceof __vaBunGlob)) return new __vaBunGlob(pattern);
        this._pattern = String(pattern);
    }
    __vaBunGlob.prototype.match = function(str) {
        return __vaGlobMatch(this._pattern, String(str));
    };
    __vaBunGlob.prototype.scanSync = function(opts) {
        opts = opts || {};
        var results = __vaGlobScan(
            this._pattern,
            opts.cwd ? String(opts.cwd) : "",
            Boolean(opts.dot),
            opts.onlyFiles !== undefined ? Boolean(opts.onlyFiles) : true,
            Boolean(opts.absolute)
        );
        return (function*() {
            for (var i = 0; i < results.length; i++) yield results[i];
        })();
    };
    __vaBunGlob.prototype.scan = function(opts) {
        var syncIter = this.scanSync(opts);
        return {
            next: function() { return Promise.resolve(syncIter.next()); },
            [Symbol.asyncIterator]: function() { return this; }
        };
    };

    var Bun = {
        version: __vaVersion,
        env: __vaEnv,
        Database: SQLiteDatabase,
        Glob: __vaBunGlob,
        file: function(path) {
            var p = __vaNormalizeFSPath(path);
            return {
                name: p,
                get size() {
                    if (!__vaFileExists(p)) return 0;
                    return __vaFSStat(p, true).size;
                },
                text: function() { return Promise.resolve(__vaReadFile(p)); },
                json: function() { return Promise.resolve(JSON.parse(__vaReadFile(p))); },
                arrayBuffer: function() {
                    var bytes = __vaFSReadBytes(p);
                    return Promise.resolve(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
                },
                bytes: function() { return Promise.resolve(__vaFSReadBytes(p)); },
                exists: function() { return Promise.resolve(__vaFileExists(p)); }
            };
        },
        write: function(path, content) {
            var p = __vaNormalizeFSPath(path);
            if (content && typeof content === "object" && typeof content.arrayBuffer === "function" && !(content instanceof Uint8Array)) {
                return content.arrayBuffer().then(function(ab) {
                    return __vaFSWriteBytes(p, new Uint8Array(ab), false);
                });
            }
            return Promise.resolve(__vaFSWriteBytes(p, content, false));
        },
        sleep: function(ms) {
            return new Promise(function(resolve) { setTimeout(resolve, Number(ms) || 0); });
        },
        nanoseconds: function() {
            return Math.floor(__vaNanoseconds());
        },
        hash: function(input) {
            return __vaBunHash(input);
        },
        deepEquals: function(a, b, strict) {
            return __vaDeepEquals(a, b, Boolean(strict));
        },
        escapeHTML: function(str) {
            return String(str)
                .replace(/&/g, "&amp;")
                .replace(/</g, "&lt;")
                .replace(/>/g, "&gt;")
                .replace(/"/g, "&quot;")
                .replace(/'/g, "&#x27;");
        },
        resolveSync: function(specifier, parent) {
            return __vaResolveModule(String(specifier), parent ? String(parent) : (__vaGetCwd() + "/index.js"));
        },
        serve: function(options) {
            if (!options || typeof options !== "object" || typeof options.fetch !== "function") {
                throw new TypeError("Bun.serve requires an options object with a fetch(request) function");
            }
            var port = options.port !== undefined ? Number(options.port) : 3000;
            var hostname = options.hostname ? String(options.hostname) : "127.0.0.1";
            var info = __vaRegisterServe(port, hostname, options.fetch);
            var server = {
                port: info.port,
                hostname: info.hostname,
                url: new URL(info.url),
                pendingRequests: 0,
                fetch: options.fetch,
                reload: function(nextOpts) {
                    if (nextOpts && typeof nextOpts.fetch === "function") {
                        options.fetch = nextOpts.fetch;
                        server.fetch = nextOpts.fetch;
                        __vaUpdateServe(info.id, nextOpts.fetch);
                    }
                },
                stop: function() {
                    __vaUnregisterServe(info.id);
                }
            };
            return server;
        },
        spawn: function(cmd) {
            throw __vaUnsupportedSubprocessError(cmd);
        },
        spawnSync: function(cmd) {
            throw __vaUnsupportedSubprocessError(cmd);
        }
    };

    function __vaUnsupportedSubprocessError(cmdOrArgv) {
        var rawHead = Array.isArray(cmdOrArgv) ? String(cmdOrArgv[0] || "") : String(cmdOrArgv || "");
        var tokens = rawHead.trim().split(/\\s+/);
        var bin = (tokens[0] || "").split("/").pop().toLowerCase();
        if (bin === "remotion" || bin === "ffmpeg" || bin === "playwright" || bin === "docker" || bin === "docker-compose" || bin === "chromium" || bin === "puppeteer") {
            return new Error("'" + bin + "' requires desktop native binaries, headless browsers, or containers and is outside the iPadOS sandbox runtime scope.");
        }
        return new Error("Subprocess execution ('" + (bin || rawHead) + "') is not supported on iPadOS.");
    }

    function __vaInvokeServeHandler(handler, reqID, method, url, headerPairs, bodyBytes) {
        try {
            var init = { method: method, headers: headerPairs };
            if (method !== "GET" && method !== "HEAD" && bodyBytes && bodyBytes.length > 0) {
                init.body = bodyBytes;
            }
            var req = new Request(url, init);
            Promise.resolve(handler(req)).then(function(resp) {
                if (!resp || typeof resp !== "object") {
                    __vaServeComplete(
                        reqID,
                        200,
                        JSON.stringify({ "Content-Type": "text/plain; charset=utf-8" }),
                        resp === undefined || resp === null ? "" : String(resp),
                        null
                    );
                    return;
                }
                var status = typeof resp.status === "number" ? resp.status : 200;
                var hdrs = {};
                if (resp.headers && typeof resp.headers.forEach === "function") {
                    resp.headers.forEach(function(v, k) { hdrs[String(k)] = String(v); });
                } else if (resp.headers && typeof resp.headers === "object") {
                    var keys = Object.keys(resp.headers);
                    for (var i = 0; i < keys.length; i++) {
                        hdrs[keys[i]] = String(resp.headers[keys[i]]);
                    }
                }
                var hdrsJSON = JSON.stringify(hdrs);
                if (typeof resp.arrayBuffer === "function") {
                    Promise.resolve(resp.arrayBuffer()).then(function(ab) {
                        __vaServeComplete(reqID, status, hdrsJSON, null, new Uint8Array(ab));
                    }, function(err) {
                        __vaServeComplete(
                            reqID,
                            500,
                            JSON.stringify({ "Content-Type": "application/json; charset=utf-8" }),
                            JSON.stringify({ error: String(err && err.message ? err.message : err) }),
                            null
                        );
                    });
                } else if (typeof resp.text === "function") {
                    Promise.resolve(resp.text()).then(function(txt) {
                        __vaServeComplete(reqID, status, hdrsJSON, String(txt), null);
                    }, function(err) {
                        __vaServeComplete(
                            reqID,
                            500,
                            JSON.stringify({ "Content-Type": "application/json; charset=utf-8" }),
                            JSON.stringify({ error: String(err && err.message ? err.message : err) }),
                            null
                        );
                    });
                } else {
                    var rawBody = resp._bodyBytes ? resp._bodyBytes : (resp.body !== undefined && resp.body !== null ? String(resp.body) : "");
                    if (rawBody instanceof Uint8Array) {
                        __vaServeComplete(reqID, status, hdrsJSON, null, rawBody);
                    } else {
                        __vaServeComplete(reqID, status, hdrsJSON, String(rawBody), null);
                    }
                }
            }, function(err) {
                __vaServeComplete(
                    reqID,
                    500,
                    JSON.stringify({ "Content-Type": "application/json; charset=utf-8" }),
                    JSON.stringify({ error: String(err && err.message ? err.message : err) }),
                    null
                );
            });
        } catch (err) {
            __vaServeComplete(
                reqID,
                500,
                JSON.stringify({ "Content-Type": "application/json; charset=utf-8" }),
                JSON.stringify({ error: String(err && err.message ? err.message : err) }),
                null
            );
        }
    }
    globalThis.__vaInvokeServeHandler = __vaInvokeServeHandler;
    """

    private static let builtinDispatcherJS = """
    var __vaBuiltinNames = [
        "assert", "assert/strict", "async_hooks", "buffer", "child_process",
        "crypto", "diagnostics_channel", "dns", "dns/promises", "events",
        "fs", "fs/promises", "http", "https", "inspector", "inspector/promises",
        "module", "net", "node:sqlite", "node:test", "os", "path", "path/posix",
        "perf_hooks", "process", "querystring", "readline", "readline/promises",
        "stream", "stream/promises", "stream/web", "string_decoder",
        "timers", "timers/promises", "tls", "tty", "url", "util", "util/types",
        "v8", "vm", "worker_threads", "zlib"
    ];
    var __vaBuiltinNameSet = Object.create(null);
    for (var __bi = 0; __bi < __vaBuiltinNames.length; __bi++) {
        var __bn = __vaBuiltinNames[__bi];
        __vaBuiltinNameSet[__bn] = true;
        if (!__bn.startsWith("node:")) {
            __vaBuiltinNameSet["node:" + __bn] = true;
        }
    }

    var __vaModuleModule = {
        builtinModules: __vaBuiltinNames.slice(),
        isBuiltin: function(specifier) {
            return Boolean(__vaBuiltinNameSet[String(specifier)]);
        },
        createRequire: function(filename) {
            return __vaCreateRequireHook(String(filename));
        },
        stripTypeScriptTypes: function(code, options) {
            if (typeof code !== "string") {
                throw new TypeError("The 'code' argument must be of type string");
            }
            return __vaStripTypeScriptTypes(code, options || null);
        },
        findPackageJSON: function(specifier, base) {
            var res = __vaFindPackageJSON(specifier === undefined ? "" : String(specifier), base || null);
            return res === null ? undefined : res;
        }
    };
    __vaModuleModule.default = __vaModuleModule;

    function __vaGetBuiltinModule(specifier) {
        switch (specifier) {
            case "bun":
                return Bun;
            case "bun:sqlite":
            case "better-sqlite3":
            case "sqlite3":
                return { Database: SQLiteDatabase, default: SQLiteDatabase };
            case "node:sqlite":
                return { DatabaseSync: SQLiteDatabase, Database: SQLiteDatabase, default: SQLiteDatabase };
            case "node:fs":
            case "fs":
                return __vaFSModule;
            case "node:fs/promises":
            case "fs/promises":
                return __vaFSPromisesModule;
            case "node:path":
            case "path":
            case "node:path/posix":
            case "path/posix":
                return __vaPathModule;
            case "node:url":
            case "url":
                return __vaURLModule;
            case "node:buffer":
            case "buffer":
                return { Buffer: Buffer, SlowBuffer: Buffer, default: { Buffer: Buffer } };
            case "node:crypto":
            case "crypto":
                return __vaCryptoModule;
            case "node:process":
            case "process":
                return process;
            case "node:os":
            case "os":
                return __vaOSModule;
            case "node:events":
            case "events":
                return EventEmitter;
            case "node:util":
            case "util":
                return __vaUtilModule;
            case "node:util/types":
            case "util/types":
                return __vaUtilTypes;
            case "node:assert":
            case "assert":
            case "node:assert/strict":
            case "assert/strict":
                return __vaAssert;
            case "node:module":
            case "module":
                return __vaModuleModule;
            case "node:child_process":
            case "child_process":
                return __vaChildProcessModule;
            case "node:stream":
            case "stream":
                return __vaStreamModule;
            case "node:stream/promises":
            case "stream/promises":
                return __vaStreamPromisesModule;
            case "node:stream/web":
            case "stream/web":
                return __vaStreamWebModule;
            case "node:http":
            case "http":
                return __vaNetHTTP.http;
            case "node:https":
            case "https":
                return __vaNetHTTP.https;
            case "node:net":
            case "net":
                return __vaNetHTTP.net;
            case "node:tls":
            case "tls":
                return __vaNetHTTP.tls;
            case "node:zlib":
            case "zlib":
                return __vaZlibModule;
            case "node:worker_threads":
            case "worker_threads":
                return __vaWorkerThreadsModule;
            case "node:async_hooks":
            case "async_hooks":
                return __vaAsyncHooksModule;
            case "node:timers":
            case "timers":
                return __vaTimersModule;
            case "node:timers/promises":
            case "timers/promises":
                return __vaTimersPromisesModule;
            case "node:perf_hooks":
            case "perf_hooks":
                return __vaPerfHooksModule;
            case "node:diagnostics_channel":
            case "diagnostics_channel":
                return __vaDiagnosticsChannelModule;
            case "node:string_decoder":
            case "string_decoder":
                return __vaStringDecoderModule;
            case "node:querystring":
            case "querystring":
                return __vaQueryStringModule;
            case "node:tty":
            case "tty":
                return __vaTTYModule;
            case "node:readline":
            case "readline":
                return __vaReadlineModule;
            case "node:readline/promises":
            case "readline/promises":
                return __vaReadlinePromisesModule;
            case "node:dns":
            case "dns":
                return __vaDNSModule;
            case "node:dns/promises":
            case "dns/promises":
                return __vaDNSPromisesModule;
            case "node:v8":
            case "v8":
                return __vaV8Module;
            case "node:vm":
            case "vm":
                return __vaVMModule;
            case "node:inspector":
            case "inspector":
            case "node:inspector/promises":
            case "inspector/promises":
                return __vaInspectorModule;
            default:
                return undefined;
        }
    }
    """
}

// MARK: - Glob Matcher

enum GlobMatcher {
    static func matches(pattern: String, path: String) -> Bool {
        let normalizedPath = path.replacingOccurrences(of: "\\", with: "/")
        let expanded = expandBraces(pattern.replacingOccurrences(of: "\\", with: "/"))
        for variant in expanded {
            if let regex = compileGlobRegex(variant) {
                let range = NSRange(location: 0, length: normalizedPath.utf16.count)
                if regex.firstMatch(in: normalizedPath, range: range) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static func expandBraces(_ pattern: String) -> [String] {
        guard let openIdx = pattern.firstIndex(of: "{") else {
            return [pattern]
        }
        var depth = 0
        var closeIdx: String.Index?
        var commas: [String.Index] = []
        var idx = openIdx
        while idx < pattern.endIndex {
            let ch = pattern[idx]
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    closeIdx = idx
                    break
                }
            } else if ch == "," && depth == 1 {
                commas.append(idx)
            }
            idx = pattern.index(after: idx)
        }
        guard let closeIdx else { return [pattern] }

        let prefix = String(pattern[..<openIdx])
        let suffix = String(pattern[pattern.index(after: closeIdx)...])
        let bodyStart = pattern.index(after: openIdx)
        var options: [String] = []
        var segStart = bodyStart
        for cIdx in commas {
            options.append(String(pattern[segStart..<cIdx]))
            segStart = pattern.index(after: cIdx)
        }
        options.append(String(pattern[segStart..<closeIdx]))

        var result: [String] = []
        for opt in options {
            for tail in expandBraces(suffix) {
                result.append(contentsOf: expandBraces(prefix + opt + tail))
            }
        }
        return result
    }

    private static func compileGlobRegex(_ pattern: String) -> NSRegularExpression? {
        let chars = Array(pattern)
        var regex = "^"
        var i = 0
        let n = chars.count

        while i < n {
            let c = chars[i]
            if c == "*" {
                if i + 1 < n && chars[i + 1] == "*" {
                    if i + 2 < n && chars[i + 2] == "/" {
                        regex += "(?:.*/)?"
                        i += 3
                        continue
                    } else {
                        regex += ".*"
                        i += 2
                        continue
                    }
                } else {
                    regex += "[^/]*"
                    i += 1
                    continue
                }
            } else if c == "?" {
                regex += "[^/]"
                i += 1
            } else if c == "[" {
                if let close = chars[(i + 1)...].firstIndex(of: "]") {
                    var inner = String(chars[(i + 1)..<close])
                    if inner.hasPrefix("!") {
                        inner = "^" + String(inner.dropFirst())
                    }
                    regex += "[\(inner)]"
                    i = close + 1
                } else {
                    regex += "\\["
                    i += 1
                }
            } else if "\\^$.|+(){}".contains(c) {
                regex += "\\\(c)"
                i += 1
            } else {
                regex.append(c)
                i += 1
            }
        }
        regex += "$"
        return try? NSRegularExpression(pattern: regex)
    }
}
