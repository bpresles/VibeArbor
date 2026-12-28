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
        guard let ctx = JSContext() else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: failed to create disposable JSContext for tsc\n")
        }
        let injectedGlobalKeys = [
            "__vaTscStdout",
            "__vaTscStderr",
            "__vaTscExit",
            "__vaTscExists",
            "__vaTscReadFile",
            "__vaTscReadFileBytes",
            "__vaTscWriteFile",
            "__vaTscMkdir",
            "__vaTscUnlink",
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

        let writeFileText: @convention(block) (String, String) -> Bool = { [weak ctx] rawPath, content in
            guard let safe = resolveSafe(rawPath) else { return false }
            let lower = safe.lowercased()
            if lower.contains("/.git/") || lower.hasSuffix("/.git") {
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

        let mkdirSync: @convention(block) (String, Bool) -> Bool = { [weak ctx] rawPath, recursive in
            guard let safe = resolveSafe(rawPath) else { return false }
            do {
                try FileManager.default.createDirectory(atPath: safe, withIntermediateDirectories: recursive)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "mkdir failed for '\(rawPath)': \(error.localizedDescription)", in: ctx)
                }
                return false
            }
        }

        let unlinkSync: @convention(block) (String) -> Bool = { [weak ctx] rawPath in
            guard let safe = resolveSafe(rawPath) else { return false }
            do {
                try FileManager.default.removeItem(atPath: safe)
                return true
            } catch {
                if let ctx {
                    ctx.exception = JSValue(newErrorFromMessage: "ENOENT: unlink failed for '\(rawPath)'", in: ctx)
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

        let utimesSync: @convention(block) (String, Double, Double) -> Void = { rawPath, atimeSec, mtimeSec in
            guard let safe = resolveSafe(rawPath) else { return }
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
        ctx.setObject(readFileText, forKeyedSubscript: "__vaTscReadFile" as NSString)
        ctx.setObject(readFileBytes, forKeyedSubscript: "__vaTscReadFileBytes" as NSString)
        ctx.setObject(writeFileText, forKeyedSubscript: "__vaTscWriteFile" as NSString)
        ctx.setObject(mkdirSync, forKeyedSubscript: "__vaTscMkdir" as NSString)
        ctx.setObject(unlinkSync, forKeyedSubscript: "__vaTscUnlink" as NSString)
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
            MiniBuffer.from = function(val) { return new MiniBuffer(val); };
            MiniBuffer.alloc = function(n) { return new MiniBuffer(new Uint8Array(n)); };
            MiniBuffer.isBuffer = function(v) { return v instanceof MiniBuffer || v instanceof Uint8Array; };
            MiniBuffer.prototype.subarray = function(start, end) {
                return new MiniBuffer(this._bytes.subarray(start || 0, end));
            };
            MiniBuffer.prototype.toString = function(enc, start, end) {
                var slice = (start !== undefined || end !== undefined)
                    ? this._bytes.subarray(start || 0, end)
                    : this._bytes;
                var normEnc = enc ? String(enc).toLowerCase() : "utf8";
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

        var fsMod = {
            existsSync: function(p) { return Boolean(__vaTscExists(String(p))); },
            readFileSync: function(p, encOrOpts) {
                var enc = typeof encOrOpts === "string"
                    ? encOrOpts
                    : (encOrOpts && typeof encOrOpts === "object" ? encOrOpts.encoding : null);
                if (enc) {
                    return __vaTscReadFile(String(p));
                }
                var bytes = __vaTscReadFileBytes(String(p));
                return bytes ? g.Buffer.from(bytes) : bytes;
            },
            writeFileSync: function(p, data) {
                return __vaTscWriteFile(String(p), typeof data === "string" ? data : String(data));
            },
            mkdirSync: function(p, opts) {
                var recursive = Boolean(opts && typeof opts === "object" && opts.recursive);
                return __vaTscMkdir(String(p), recursive);
            },
            unlinkSync: function(p) {
                return __vaTscUnlink(String(p));
            },
            statSync: function(p, opts) {
                var raw = __vaTscStat(String(p), true);
                if (!raw) {
                    if (opts && opts.throwIfNoEntry === false) return undefined;
                    var err = new Error("ENOENT: no such file or directory, stat '" + p + "'");
                    err.code = "ENOENT";
                    throw err;
                }
                return makeStatObj(raw);
            },
            lstatSync: function(p, opts) {
                var raw = __vaTscStat(String(p), false);
                if (!raw) {
                    if (opts && opts.throwIfNoEntry === false) return undefined;
                    var err = new Error("ENOENT: no such file or directory, lstat '" + p + "'");
                    err.code = "ENOENT";
                    throw err;
                }
                return makeStatObj(raw);
            },
            readdirSync: function(p, opts) {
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
            },
            realpathSync: makeRealpathFn(),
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
