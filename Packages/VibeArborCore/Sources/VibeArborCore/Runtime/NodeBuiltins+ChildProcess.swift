import Foundation
import JavaScriptCore

extension NodeBuiltins {
    static let maxChildProcessDepth = 4

    private static let jsToolchainCommands: Set<String> = [
        "bun", "node", "bunx", "npx", "npm", "pnpm", "pnpx",
        "vite", "vitest", "jest", "eslint", "biome", "prettier",
        "tsc", "rollup", "rolldown",
    ]

    private static let desktopUnsupportedBinaries: Set<String> = [
        "remotion", "ffmpeg", "playwright", "docker",
        "docker-compose", "chromium", "puppeteer",
    ]

    private static let coreutilCommands: Set<String> = [
        "true", ":", "false", "echo", "mkdir", "rm", "pwd", "cat", "ls",
    ]

    static func installChildProcessBindings(on context: JSContext, session: JSSession) {
        let execSyncBridge: @convention(block) (String, JSValue, Bool, JSValue, JSValue) -> Any = {
            [weak session] commandOrBin, argsVal, isShellMode, optionsVal, stdinVal in
            guard let session else {
                return ["exitCode": 1, "code": "EIO", "stdout": "", "stderr": "Session closed"]
            }
            let args = (argsVal.toArray() ?? []).map { String(describing: $0) }
            let opts = extractChildOptions(optionsVal, defaultCwd: session.cwd, baseEnv: session.env, sandbox: session.sandbox)
            if let cwdErr = opts.cwdError {
                return ["exitCode": 1, "code": "ENOENT", "stdout": "", "stderr": cwdErr]
            }
            let stdinText: String? = stdinVal.isString ? stdinVal.toString() : nil

            let result = executeSubprocessSync(
                commandOrBin: commandOrBin,
                args: args,
                isShellMode: isShellMode,
                cwd: opts.cwd,
                env: opts.env,
                stdin: stdinText,
                session: session
            )
            return result.toJSDictionary()
        }

        let execAsyncBridge: @convention(block) (String, JSValue, Bool, JSValue, JSValue, JSValue) -> Void = {
            [weak session] commandOrBin, argsVal, isShellMode, optionsVal, stdinVal, callbackVal in
            guard let session else { return }
            let args = (argsVal.toArray() ?? []).map { String(describing: $0) }
            let opts = extractChildOptions(optionsVal, defaultCwd: session.cwd, baseEnv: session.env, sandbox: session.sandbox)
            let stdinText: String? = stdinVal.isString ? stdinVal.toString() : nil

            if let cwdErr = opts.cwdError {
                let errDict: [String: Any] = ["exitCode": 1, "code": "ENOENT", "stdout": "", "stderr": cwdErr]
                _ = callbackVal.call(withArguments: [errDict])
                return
            }

            let cbBox = ChildProcessCallbackBox(callback: callbackVal)
            session.eventLoop.incrementPendingAsync()

            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = executeSubprocessSync(
                    commandOrBin: commandOrBin,
                    args: args,
                    isShellMode: isShellMode,
                    cwd: opts.cwd,
                    env: opts.env,
                    stdin: stdinText,
                    session: session
                )

                let enqueued = session.eventLoop.enqueueAsync {
                    defer { session.eventLoop.decrementPendingAsync() }
                    guard let ctx = session.context else { return }
                    _ = cbBox.callback.call(withArguments: [outcome.toJSDictionary()])
                    _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                }
                if !enqueued {
                    session.eventLoop.decrementPendingAsync()
                }
            }
        }

        context.setObject(execSyncBridge, forKeyedSubscript: "__vaChildExecSync" as NSString)
        context.setObject(execAsyncBridge, forKeyedSubscript: "__vaChildExecAsync" as NSString)
        _ = context.evaluateScript(childProcessJS)
    }

    private final class ChildProcessCallbackBox: @unchecked Sendable {
        let callback: JSValue
        init(callback: JSValue) {
            self.callback = callback
        }
    }

    private struct SubprocessOutcome: Sendable {
        let exitCode: Int32
        let errorCode: String?
        let errorMessage: String?
        let stdout: String
        let stderr: String

        func toJSDictionary() -> [String: Any] {
            var dict: [String: Any] = [
                "exitCode": Int(exitCode),
                "stdout": stdout,
                "stderr": stderr,
            ]
            if let errorCode { dict["code"] = errorCode }
            if let errorMessage { dict["errorMessage"] = errorMessage }
            return dict
        }
    }

    private static let blockedChildEnvKeys: Set<String> = [
        "VIBEARBOR_SANDBOX_ROOT",
        "VIBEARBOR_TOOLING_RUNTIME_DIR",
        "VIBEARBOR_CHILD_DEPTH",
        "VIBEARBOR_SHARED_PKG_STORE_DIR",
        "VIBEARBOR_PNPM_STORE_DIR",
        "VIBEARBOR_NPM_CACHE_DIR",
    ]

    private static func extractChildOptions(
        _ val: JSValue,
        defaultCwd: String,
        baseEnv: [String: String],
        sandbox: SandboxPolicy
    ) -> (cwd: String, env: [String: String], cwdError: String?) {
        var effectiveCwd = defaultCwd
        var effectiveEnv = baseEnv
        for blockedKey in blockedChildEnvKeys {
            effectiveEnv.removeValue(forKey: blockedKey)
        }

        if val.isObject && !val.isNull && !val.isUndefined {
            if let cwdVal = val.objectForKeyedSubscript("cwd"), cwdVal.isString,
               let rawCwd = cwdVal.toString(), !rawCwd.isEmpty
            {
                switch sandbox.resolvePath(rawCwd, relativeTo: defaultCwd) {
                case let .success(safe):
                    effectiveCwd = safe
                case let .failure(err):
                    return (defaultCwd, effectiveEnv, err.localizedDescription)
                }
            }
            if let envVal = val.objectForKeyedSubscript("env"),
               envVal.isObject && !envVal.isNull && !envVal.isUndefined,
               let dict = envVal.toDictionary()
            {
                var nextEnv: [String: String] = [:]
                for (k, v) in dict {
                    let keyStr = String(describing: k)
                    if blockedChildEnvKeys.contains(keyStr) { continue }
                    nextEnv[keyStr] = String(describing: v)
                }
                effectiveEnv = nextEnv
            }
        }
        return (effectiveCwd, effectiveEnv, nil)
    }

    private static func executeSubprocessSync(
        commandOrBin: String,
        args: [String],
        isShellMode: Bool,
        cwd: String,
        env: [String: String],
        stdin: String?,
        session: JSSession
    ) -> SubprocessOutcome {
        let currentDepth = session.childDepth
        guard currentDepth < maxChildProcessDepth else {
            return SubprocessOutcome(
                exitCode: 1,
                errorCode: "EAGAIN",
                errorMessage: "EAGAIN: Maximum child process recursion depth (\(maxChildProcessDepth)) exceeded",
                stdout: "",
                stderr: "EAGAIN: Maximum child process recursion depth (\(maxChildProcessDepth)) exceeded\n"
            )
        }

        var argv: [String]
        if isShellMode {
            argv = PackageScriptParser.tokenizeSegment(commandOrBin)
        } else {
            argv = [commandOrBin] + args
        }

        guard let first = argv.first, !first.isEmpty else {
            return SubprocessOutcome(
                exitCode: 1,
                errorCode: "ENOENT",
                errorMessage: "spawn ENOENT",
                stdout: "",
                stderr: "spawn ENOENT\n"
            )
        }

        // Unwrap `sh -c "..."`, `bash -c "..."`, `zsh -c "..."`
        var head = URL(fileURLWithPath: first).lastPathComponent.lowercased()
        if (head == "sh" || head == "bash" || head == "zsh"),
           argv.count >= 3, argv[1] == "-c"
        {
            let innerTokens = PackageScriptParser.tokenizeSegment(argv[2])
            if let innerFirst = innerTokens.first {
                argv = innerTokens
                head = URL(fileURLWithPath: innerFirst).lastPathComponent.lowercased()
            } else {
                return SubprocessOutcome(exitCode: 0, errorCode: nil, errorMessage: nil, stdout: "", stderr: "")
            }
        }

        if desktopUnsupportedBinaries.contains(head) {
            let msg = "'\(head)' requires desktop native binaries, headless browsers, or containers and is outside the iPadOS sandbox runtime scope."
            return SubprocessOutcome(exitCode: 1, errorCode: "ENOTSUP", errorMessage: msg, stdout: "", stderr: msg + "\n")
        }

        var childEnv = env
        childEnv.removeValue(forKey: "VIBEARBOR_TOOLING_RUNTIME_DIR")
        childEnv["VIBEARBOR_CHILD_DEPTH"] = String(currentDepth + 1)
        childEnv["VIBEARBOR_SANDBOX_ROOT"] = session.sandbox.resolvedRoot

        // 1. JS toolchain commands -> fresh isolated VibeArborJSRuntime on background thread
        if jsToolchainCommands.contains(head) {
            var normalizedArgv = argv
            normalizedArgv[0] = head

            let box = SyncResultBox()
            let sem = DispatchSemaphore(value: 0)
            let compiler = session.moduleCompiler
            let urlSession = session.urlSession
            let onServeRequest = session.onServeRequest
            let onServeStop = session.onServeStop
            let onExternalCommand = session.onExternalCommand
            let onShellStep = session.onShellStep

            let capturedArgv = normalizedArgv
            let capturedEnv = childEnv

            DispatchQueue.global(qos: .userInitiated).async {
                let childRuntime = VibeArborJSRuntime(
                    moduleCompiler: compiler,
                    urlSession: urlSession,
                    onServeRequest: onServeRequest,
                    onServeStop: onServeStop,
                    onShellStep: onShellStep,
                    onExternalCommand: onExternalCommand
                )
                box.result = childRuntime.execute(argv: capturedArgv, cwd: cwd, env: capturedEnv)
                sem.signal()
            }
            sem.wait()
            let res = box.result
            return SubprocessOutcome(
                exitCode: res.exitCode,
                errorCode: res.exitCode == 0 ? nil : "ERR_CHILD_PROCESS",
                errorMessage: res.exitCode == 0 ? nil : "Command failed: \(normalizedArgv.joined(separator: " "))",
                stdout: res.stdout,
                stderr: res.stderr
            )
        }

        // 2. External command hook (e.g. git, curl, ssh-keygen, varbor)
        if let onExternalCommand = session.onExternalCommand {
            let box = SyncResultBox()
            let sem = DispatchSemaphore(value: 0)
            let capturedArgv = argv
            let capturedEnv = childEnv
            Task.detached(priority: .userInitiated) {
                box.result = await onExternalCommand(capturedArgv, cwd, capturedEnv, stdin)
                sem.signal()
            }
            sem.wait()
            let res = box.result
            if res.exitCode == 127 {
                let msg = "spawn \(head) ENOENT"
                return SubprocessOutcome(exitCode: 127, errorCode: "ENOENT", errorMessage: msg, stdout: res.stdout, stderr: res.stderr.isEmpty ? msg : res.stderr)
            }
            return SubprocessOutcome(
                exitCode: res.exitCode,
                errorCode: res.exitCode == 0 ? nil : "ERR_CHILD_PROCESS",
                errorMessage: res.exitCode == 0 ? nil : (res.stderr.isEmpty ? "Command failed with exit code \(res.exitCode)" : res.stderr),
                stdout: res.stdout,
                stderr: res.stderr
            )
        }

        // 3. Optional onShellStep hook
        if let onShellStep = session.onShellStep, coreutilCommands.contains(head) || head == "git" {
            let box = SyncResultBox()
            let sem = DispatchSemaphore(value: 0)
            let cmdLine = argv.joined(separator: " ")
            let capturedEnv = childEnv
            Task.detached(priority: .userInitiated) {
                box.result = await onShellStep(cmdLine, cwd, capturedEnv)
                sem.signal()
            }
            sem.wait()
            let res = box.result
            return SubprocessOutcome(
                exitCode: res.exitCode,
                errorCode: res.exitCode == 0 ? nil : "ERR_CHILD_PROCESS",
                errorMessage: res.exitCode == 0 ? nil : res.stderr,
                stdout: res.stdout,
                stderr: res.stderr
            )
        }

        // 4. Built-in fallback coreutils
        if coreutilCommands.contains(head) {
            let res = runCoreutil(head: head, args: Array(argv.dropFirst()), cwd: cwd, sandbox: session.sandbox)
            return SubprocessOutcome(
                exitCode: res.exitCode,
                errorCode: res.exitCode == 0 ? nil : "ERR_CHILD_PROCESS",
                errorMessage: res.exitCode == 0 ? nil : res.stderr,
                stdout: res.stdout,
                stderr: res.stderr
            )
        }

        // 5. Unknown binary -> ENOENT
        let msg = "spawn \(head) ENOENT"
        return SubprocessOutcome(
            exitCode: 127,
            errorCode: "ENOENT",
            errorMessage: msg,
            stdout: "",
            stderr: msg + "\n"
        )
    }

    private final class SyncResultBox: @unchecked Sendable {
        var result = JSExecutionResult(exitCode: 1, stdout: "", stderr: "")
    }

    private static func runCoreutil(head: String, args: [String], cwd: String, sandbox: SandboxPolicy) -> JSExecutionResult {
        switch head {
        case "pwd":
            return JSExecutionResult(exitCode: 0, stdout: cwd + "\n", stderr: "")
        case "cat":
            var combined = ""
            for rawPath in args where !rawPath.hasPrefix("-") {
                switch sandbox.resolvePath(rawPath, relativeTo: cwd) {
                case let .success(safe):
                    if let txt = try? String(contentsOfFile: safe, encoding: .utf8) {
                        combined += txt
                    } else {
                        return JSExecutionResult(exitCode: 1, stdout: combined, stderr: "cat: \(rawPath): No such file or directory\n")
                    }
                case let .failure(err):
                    return JSExecutionResult(exitCode: 1, stdout: combined, stderr: "\(err.localizedDescription)\n")
                }
            }
            return JSExecutionResult(exitCode: 0, stdout: combined, stderr: "")
        case "ls":
            let target = args.first(where: { !$0.hasPrefix("-") }) ?? "."
            switch sandbox.resolvePath(target, relativeTo: cwd) {
            case let .success(safe):
                let items = (try? FileManager.default.contentsOfDirectory(atPath: safe).sorted()) ?? []
                return JSExecutionResult(exitCode: 0, stdout: items.joined(separator: "\n") + (items.isEmpty ? "" : "\n"), stderr: "")
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        default:
            let command = ([head] + args).joined(separator: " ")
            return VibeArborJSRuntime.runFallbackShellStep(command: command, cwd: cwd, sandbox: sandbox)
        }
    }

    private static let childProcessJS = """
    var __vaChildProcessModule = (function() {
        var Readable = __vaStreamModule.Readable;
        var Writable = __vaStreamModule.Writable;
        var nextChildPid = 2000;

        // If this process was forked via child_process.fork(), wire process.send / process.on('message').
        if (__vaEnv && __vaEnv.VIBEARBOR_IPC_FORK === "1" && __vaWorkerThreadsModule && __vaWorkerThreadsModule.parentPort) {
            var pPort = __vaWorkerThreadsModule.parentPort;
            process.connected = true;
            process.send = function(msg) {
                if (!process.connected) return false;
                pPort.postMessage(msg);
                return true;
            };
            process.disconnect = function() {
                process.connected = false;
                pPort.close();
            };
            if (!process._events) {
                EventEmitter.call(process);
                Object.keys(EventEmitter.prototype).forEach(function(k) {
                    if (typeof EventEmitter.prototype[k] === "function" && typeof process[k] !== "function") {
                        process[k] = EventEmitter.prototype[k].bind(process);
                    }
                });
            }
            var origProcessOn = process.on;
            process.on = function(ev, fn) {
                if (ev === "message" && !process._ipcWired) {
                    process._ipcWired = true;
                    pPort.on("message", function(msg) {
                        process.emit("message", msg);
                    });
                }
                return origProcessOn.call(process, ev, fn);
            };
            process.addListener = process.on;
        }

        function formatOutput(str, encoding) {
            if (encoding && encoding !== "buffer") {
                return str;
            }
            return Buffer.from(str || "", "utf8");
        }

        function makeExecError(res) {
            var msg = res.errorMessage || res.stderr || ("Command failed with exit code " + res.exitCode);
            var err = new Error(msg);
            if (res.code) err.code = res.code;
            err.status = res.exitCode;
            err.stdout = res.stdout || "";
            err.stderr = res.stderr || "";
            return err;
        }

        function spawnSync(command, args, options) {
            if (!Array.isArray(args) && args && typeof args === "object") {
                options = args;
                args = [];
            }
            args = Array.isArray(args) ? args.map(String) : [];
            options = options || {};
            var isShell = Boolean(options.shell);
            var cmdLine = isShell && args.length > 0 ? (String(command) + " " + args.join(" ")) : String(command);
            var res = __vaChildExecSync(cmdLine, isShell ? [] : args, isShell, options, options.input !== undefined ? String(options.input) : null);
            var enc = options.encoding;
            var stdoutVal = formatOutput(res.stdout || "", enc);
            var stderrVal = formatOutput(res.stderr || "", enc);
            var errObj = (res.exitCode !== 0 && res.code && res.code !== "ERR_CHILD_PROCESS") ? makeExecError(res) : undefined;
            if (!errObj && res.code === "ENOENT") errObj = makeExecError(res);
            return {
                pid: nextChildPid++,
                output: [null, stdoutVal, stderrVal],
                stdout: stdoutVal,
                stderr: stderrVal,
                status: res.exitCode,
                signal: null,
                error: errObj
            };
        }

        function execSync(command, options) {
            options = options || {};
            var res = __vaChildExecSync(String(command), [], true, options, options.input !== undefined ? String(options.input) : null);
            if (res.exitCode !== 0) {
                throw makeExecError(res);
            }
            return formatOutput(res.stdout || "", options.encoding);
        }

        function execFileSync(file, args, options) {
            if (!Array.isArray(args) && args && typeof args === "object") {
                options = args;
                args = [];
            }
            args = Array.isArray(args) ? args.map(String) : [];
            options = options || {};
            var res = __vaChildExecSync(String(file), args, false, options, options.input !== undefined ? String(options.input) : null);
            if (res.exitCode !== 0) {
                throw makeExecError(res);
            }
            return formatOutput(res.stdout || "", options.encoding);
        }

        function ChildProcess() {
            EventEmitter.call(this);
            this.pid = nextChildPid++;
            this.exitCode = null;
            this.signalCode = null;
            this.killed = false;
            this.connected = false;
            this.stdout = new Readable();
            this.stderr = new Readable();
            this.stdin = new Writable();
        }
        ChildProcess.prototype = Object.create(EventEmitter.prototype);
        ChildProcess.prototype.constructor = ChildProcess;
        ChildProcess.prototype.kill = function() {
            this.killed = true;
            return true;
        };
        ChildProcess.prototype.ref = function() { return this; };
        ChildProcess.prototype.unref = function() { return this; };

        function emitCloseAfterStdio(child, code) {
            queueMicrotask(function() {
                queueMicrotask(function() {
                    child.emit("close", code, null);
                });
            });
        }

        function spawn(command, args, options) {
            if (!Array.isArray(args) && args && typeof args === "object") {
                options = args;
                args = [];
            }
            args = Array.isArray(args) ? args.map(String) : [];
            options = options || {};
            var child = new ChildProcess();
            var isShell = Boolean(options.shell);
            var cmdLine = isShell && args.length > 0 ? (String(command) + " " + args.join(" ")) : String(command);

            __vaChildExecAsync(cmdLine, isShell ? [] : args, isShell, options, null, function(res) {
                if (res.code === "ENOENT" || res.code === "EAGAIN" || res.code === "ENOTSUP") {
                    child.exitCode = res.exitCode;
                    child.emit("error", makeExecError(res));
                    child.stdout.push(null);
                    child.stderr.push(null);
                    emitCloseAfterStdio(child, res.exitCode);
                    return;
                }
                if (res.stdout) child.stdout.push(Buffer.from(res.stdout, "utf8"));
                child.stdout.push(null);
                if (res.stderr) child.stderr.push(Buffer.from(res.stderr, "utf8"));
                child.stderr.push(null);
                child.exitCode = res.exitCode;
                child.emit("exit", res.exitCode, null);
                emitCloseAfterStdio(child, res.exitCode);
            });
            return child;
        }

        function exec(command, options, callback) {
            if (typeof options === "function") {
                callback = options;
                options = {};
            }
            options = options || {};
            var child = new ChildProcess();
            var wrappedCb = typeof callback === "function" ? __vaAlsWrapCallback(callback) : null;
            __vaChildExecAsync(String(command), [], true, options, null, function(res) {
                if (res.stdout) child.stdout.push(Buffer.from(res.stdout, "utf8"));
                child.stdout.push(null);
                if (res.stderr) child.stderr.push(Buffer.from(res.stderr, "utf8"));
                child.stderr.push(null);
                child.exitCode = res.exitCode;
                var err = res.exitCode !== 0 ? makeExecError(res) : null;
                if (wrappedCb) {
                    wrappedCb(err, res.stdout || "", res.stderr || "");
                }
                child.emit("exit", res.exitCode, null);
                emitCloseAfterStdio(child, res.exitCode);
            });
            return child;
        }

        function execFile(file, args, options, callback) {
            if (typeof args === "function") {
                callback = args;
                args = [];
                options = {};
            } else if (typeof options === "function") {
                callback = options;
                if (!Array.isArray(args)) {
                    options = args || {};
                    args = [];
                } else {
                    options = {};
                }
            }
            args = Array.isArray(args) ? args.map(String) : [];
            options = options || {};
            var child = new ChildProcess();
            var wrappedCb = typeof callback === "function" ? __vaAlsWrapCallback(callback) : null;
            __vaChildExecAsync(String(file), args, false, options, null, function(res) {
                if (res.stdout) child.stdout.push(Buffer.from(res.stdout, "utf8"));
                child.stdout.push(null);
                if (res.stderr) child.stderr.push(Buffer.from(res.stderr, "utf8"));
                child.stderr.push(null);
                child.exitCode = res.exitCode;
                var err = res.exitCode !== 0 ? makeExecError(res) : null;
                if (wrappedCb) {
                    wrappedCb(err, res.stdout || "", res.stderr || "");
                }
                child.emit("exit", res.exitCode, null);
                emitCloseAfterStdio(child, res.exitCode);
            });
            return child;
        }

        function fork(modulePath, args, options) {
            if (!Array.isArray(args) && args && typeof args === "object") {
                options = args;
                args = [];
            }
            args = Array.isArray(args) ? args.map(String) : [];
            options = options || {};
            var envCopy = Object.assign({}, __vaEnv, options.env || {}, { VIBEARBOR_IPC_FORK: "1" });
            var Worker = __vaWorkerThreadsModule.Worker;
            var child = new ChildProcess();
            child.connected = true;

            var worker = new Worker(String(modulePath), {
                argv: args,
                env: envCopy,
                _isFork: true
            });
            child._worker = worker;
            child.pid = worker.threadId > 0 ? (3000 + worker.threadId) : child.pid;

            worker.on("message", function(msg) {
                child.emit("message", msg);
            });
            worker.on("error", function(err) {
                child.emit("error", err);
            });
            worker.on("exit", function(code) {
                child.connected = false;
                child.exitCode = code;
                child.stdout.push(null);
                child.stderr.push(null);
                child.emit("exit", code, null);
                child.emit("close", code, null);
            });

            child.send = function(message) {
                if (!child.connected) return false;
                worker.postMessage(message);
                return true;
            };
            child.disconnect = function() {
                child.connected = false;
                worker.terminate();
            };
            child.kill = function() {
                child.killed = true;
                child.connected = false;
                worker.terminate();
                return true;
            };
            return child;
        }

        var mod = {
            ChildProcess: ChildProcess,
            spawn: spawn,
            spawnSync: spawnSync,
            exec: exec,
            execSync: execSync,
            execFile: execFile,
            execFileSync: execFileSync,
            fork: fork
        };
        mod.default = mod;
        return mod;
    })();
    """
}
