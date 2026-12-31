import Foundation
import JavaScriptCore
import VibeArborContracts

/// Discovered Vitest / Jest configuration for a test run.
public struct TestProjectConfig: Sendable, Equatable {
    public var configPath: String?
    public var globals: Bool
    public var setupFiles: [String]
    public var include: [String]
    public var exclude: [String]
    public var alias: [String: String]
    public var environment: String?
    public var testTimeoutMs: Int?
    public var rootDir: String?
    public var testRegex: [String]
    public var env: [String: String]
    public var domURL: String?

    public init(
        configPath: String? = nil,
        globals: Bool = false,
        setupFiles: [String] = [],
        include: [String] = [],
        exclude: [String] = [],
        alias: [String: String] = [:],
        environment: String? = nil,
        testTimeoutMs: Int? = nil,
        rootDir: String? = nil,
        testRegex: [String] = [],
        env: [String: String] = [:],
        domURL: String? = nil
    ) {
        self.configPath = configPath
        self.globals = globals
        self.setupFiles = setupFiles
        self.include = include
        self.exclude = exclude
        self.alias = alias
        self.environment = environment
        self.testTimeoutMs = testTimeoutMs
        self.rootDir = rootDir
        self.testRegex = testRegex
        self.env = env
        self.domURL = domURL
    }
}

public enum TestConfigError: Error, LocalizedError, Sendable {
    case configNotFound(String)
    case evaluationFailed(String, String)

    public var errorDescription: String? {
        switch self {
        case let .configNotFound(path):
            return "Test config file not found: '\(path)'"
        case let .evaluationFailed(path, reason):
            return "Failed to evaluate test config '\(path)': \(reason)"
        }
    }
}

/// Discovers and evaluates `vitest.config.*`, `vite.config.*`, `jest.config.*`, and `package.json#jest`
/// inside a disposable sandboxed `JSSession`, and parses `@vitest-environment` / `@jest-environment` docblocks.
public enum TestConfigLoader {
    private static let vitestConfigCandidates = [
        "vitest.config.ts",
        "vitest.config.mts",
        "vitest.config.js",
        "vitest.config.mjs",
    ]

    private static let viteConfigCandidates = [
        "vite.config.ts",
        "vite.config.mts",
        "vite.config.js",
        "vite.config.mjs",
    ]

    private static let jestConfigCandidates = [
        "jest.config.ts",
        "jest.config.js",
        "jest.config.mjs",
        "jest.config.cjs",
        "jest.config.json",
    ]

    public static func loadConfig(
        cwd: String,
        explicitConfigPath: String?,
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling,
        invokedTool: String = "vitest"
    ) -> Result<TestProjectConfig, Error> {
        let fm = FileManager.default

        if let explicitConfigPath, !explicitConfigPath.isEmpty {
            switch sandbox.resolvePath(explicitConfigPath, relativeTo: cwd) {
            case let .failure(err):
                return .failure(err)
            case let .success(safePath):
                guard fm.fileExists(atPath: safePath) else {
                    return .failure(TestConfigError.configNotFound(explicitConfigPath))
                }
                let isJest = (safePath as NSString).lastPathComponent.lowercased().hasPrefix("jest")
                return evaluateConfigFile(
                    at: safePath,
                    isJestConfig: isJest,
                    cwd: cwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler
                )
            }
        }

        let normalizedTool = invokedTool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedTool == "bun" || normalizedTool == "node" {
            // `bun test` and `node --test` never auto-load vite.config.*, vitest.config.*, or jest.config.*
            // unless an explicit --config path was passed.
            return .success(TestProjectConfig())
        }

        if normalizedTool == "jest" {
            for candidate in jestConfigCandidates {
                if case let .success(safePath) = sandbox.resolvePath(candidate, relativeTo: cwd),
                   fm.fileExists(atPath: safePath)
                {
                    return evaluateConfigFile(
                        at: safePath,
                        isJestConfig: true,
                        cwd: cwd,
                        env: env,
                        sandbox: sandbox,
                        urlSession: urlSession,
                        moduleCompiler: moduleCompiler
                    )
                }
            }

            if case let .success(pkgPath) = sandbox.resolvePath("package.json", relativeTo: cwd),
               let data = fm.contents(atPath: pkgPath),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let jestDict = json["jest"] as? [String: Any]
            {
                return parseConfigDictionary(
                    jestDict,
                    rootDict: jestDict,
                    configPath: pkgPath,
                    isJestConfig: true,
                    configDir: (pkgPath as NSString).deletingLastPathComponent,
                    sandbox: sandbox
                )
            }

            return .success(TestProjectConfig())
        }

        for candidate in vitestConfigCandidates {
            if case let .success(safePath) = sandbox.resolvePath(candidate, relativeTo: cwd),
               fm.fileExists(atPath: safePath)
            {
                return evaluateConfigFile(
                    at: safePath,
                    isJestConfig: false,
                    cwd: cwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler
                )
            }
        }

        for candidate in viteConfigCandidates {
            if case let .success(safePath) = sandbox.resolvePath(candidate, relativeTo: cwd),
               fm.fileExists(atPath: safePath)
            {
                return evaluateConfigFile(
                    at: safePath,
                    isJestConfig: false,
                    cwd: cwd,
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler
                )
            }
        }

        return .success(TestProjectConfig())
    }

    private static func evaluateConfigFile(
        at safePath: String,
        isJestConfig: Bool,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling
    ) -> Result<TestProjectConfig, Error> {
        let configDir = (safePath as NSString).deletingLastPathComponent

        if safePath.lowercased().hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: safePath),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return .failure(TestConfigError.evaluationFailed(safePath, "Invalid JSON"))
            }
            return parseConfigDictionary(
                dict,
                rootDict: dict,
                configPath: safePath,
                isJestConfig: true,
                configDir: configDir,
                sandbox: sandbox
            )
        }

        return autoreleasepool {
            let toolName = isJestConfig ? "jest" : "vitest"
            guard let session = JSSession(
                cwd: cwd,
                argv: [toolName, "--config", safePath],
                env: env,
                sandbox: sandbox,
                urlSession: urlSession,
                moduleCompiler: moduleCompiler,
                invokedTool: toolName
            ) else {
                return .failure(TestConfigError.evaluationFailed(safePath, "Failed to allocate JSSession"))
            }
            defer { session.closeAll() }

            let extractedJSON: (jsonString: String?, error: String?) = session.eventLoop.performSync {
                guard let ctx = session.context else {
                    return (nil, "runtime session unavailable")
                }

                // Install lightweight `vitest/config`, `vite`, and common Vite build plugin mocks
                // so `defineConfig(...)` and `vite.config.*` evaluate cleanly without native/jiti deps.
                if !isJestConfig {
                    _ = ctx.evaluateScript("""
                    var __vaConfigHelper = {
                        defineConfig: function(cfg) {
                            return typeof cfg === "function"
                                ? cfg({ mode: "test", command: "serve", isSsrBuild: false, isPreview: false })
                                : cfg;
                        },
                        mergeConfig: function(a, b) {
                            return Object.assign({}, a || {}, b || {});
                        },
                        loadEnv: function(_mode, _envDir, _prefixes) {
                            return {};
                        },
                        normalizePath: function(p) {
                            return typeof p === "string" ? p.replace(/\\\\/g, "/") : String(p);
                        },
                        searchForWorkspaceRoot: function(d) {
                            return d;
                        }
                    };
                    var __vaMakeNoopVitePluginMock = function(pluginName) {
                        return function() {
                            var pluginFn = function() { return { name: pluginName }; };
                            pluginFn.__esModule = true;
                            pluginFn.default = pluginFn;
                            pluginFn.VitePWA = pluginFn;
                            pluginFn.svgr = pluginFn;
                            pluginFn.tsconfigPaths = pluginFn;
                            pluginFn.dts = pluginFn;
                            return pluginFn;
                        };
                    };
                    """)
                    if let helper = ctx.objectForKeyedSubscript("__vaConfigHelper") {
                        session.moduleLoader?.registerModuleMock(specifier: "vitest/config", fromFile: safePath, factory: helper)
                        session.moduleLoader?.registerModuleMock(specifier: "vite", fromFile: safePath, factory: helper)
                    }
                    if let mockFactoryBuilder = ctx.objectForKeyedSubscript("__vaMakeNoopVitePluginMock") {
                        for pluginSpecifier in [
                            "@vitejs/plugin-react",
                            "@vitejs/plugin-react-swc",
                            "@tailwindcss/vite",
                            "vite-plugin-svgr",
                            "@vitejs/plugin-vue",
                            "vite-tsconfig-paths",
                            "vite-plugin-pwa",
                            "vite-plugin-dts",
                        ] {
                            if let factory = mockFactoryBuilder.call(withArguments: [pluginSpecifier]) {
                                session.moduleLoader?.registerModuleMock(
                                    specifier: pluginSpecifier,
                                    fromFile: safePath,
                                    factory: factory
                                )
                            }
                        }
                    }
                }

                let loaded = session.moduleLoader?.loadEntry(filePath: safePath)
                if let err = session.lastError {
                    return (nil, err)
                }
                if let exc = ctx.exception {
                    let msg = exc.toString() ?? "Unknown exception"
                    ctx.exception = nil
                    return (nil, msg)
                }

                ctx.setObject(loaded, forKeyedSubscript: "__vaLoadedConfig" as NSString)
                let serialized = ctx.evaluateScript("""
                (function() {
                    var raw = __vaLoadedConfig;
                    if (raw && raw.__esModule && raw.default !== undefined) raw = raw.default;
                    else if (raw && typeof raw === "object" && raw.default !== undefined && Object.keys(raw).length === 1) raw = raw.default;
                    if (typeof raw === "function") {
                        raw = raw({ mode: "test", command: "serve", isSsrBuild: false, isPreview: false });
                    }
                    var ancestors = [];
                    return JSON.stringify(raw || {}, function(_k, v) {
                        if (typeof v === "bigint") return String(v);
                        if (v && typeof v === "object") {
                            while (ancestors.length > 0 && ancestors[ancestors.length - 1] !== this) {
                                ancestors.pop();
                            }
                            if (ancestors.indexOf(v) !== -1) return undefined;
                            ancestors.push(v);
                        }
                        return v;
                    });
                })();
                """)
                ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaLoadedConfig" as NSString)
                if let err = session.lastError {
                    return (nil, err)
                }
                return (serialized?.toString(), nil)
            } ?? (nil, "Event loop stopped")

            if let err = extractedJSON.error {
                return .failure(TestConfigError.evaluationFailed(safePath, err))
            }
            guard let jsonStr = extractedJSON.jsonString,
                  let data = jsonStr.data(using: .utf8),
                  let rootDict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return .failure(TestConfigError.evaluationFailed(safePath, "Config did not export a serializable object"))
            }

            let targetDict: [String: Any]
            if isJestConfig {
                targetDict = rootDict
            } else {
                targetDict = (rootDict["test"] as? [String: Any]) ?? [:]
            }

            return parseConfigDictionary(
                targetDict,
                rootDict: rootDict,
                configPath: safePath,
                isJestConfig: isJestConfig,
                configDir: configDir,
                sandbox: sandbox
            )
        }
    }

    private static func parseConfigDictionary(
        _ dict: [String: Any],
        rootDict: [String: Any],
        configPath: String,
        isJestConfig: Bool,
        configDir: String,
        sandbox: SandboxPolicy
    ) -> Result<TestProjectConfig, Error> {
        var config = TestProjectConfig(configPath: configPath)

        // rootDir (Jest `rootDir` or Vitest `test.root`)
        if let rawRootDir = (dict["rootDir"] as? String) ?? (dict["root"] as? String), !rawRootDir.isEmpty {
            switch sandbox.resolvePath(rawRootDir, relativeTo: configDir) {
            case let .success(safeRoot):
                config.rootDir = safeRoot
            case let .failure(err):
                return .failure(err)
            }
        }
        let effectiveRootDir = config.rootDir ?? configDir
        let expandRootDir: (String) -> String = { raw in
            raw.replacingOccurrences(of: "<rootDir>", with: effectiveRootDir)
        }

        // globals (Vitest `test.globals` or Jest `globals`)
        if let g = dict["globals"] as? Bool {
            config.globals = g
        } else if isJestConfig {
            // Jest injects describe/test/it/expect/jest globally by default
            config.globals = true
        }

        // environment (`test.environment` or Jest `testEnvironment`)
        let rawEnv = (dict["environment"] as? String) ?? (dict["testEnvironment"] as? String)
        if let rawEnv, !rawEnv.isEmpty {
            config.environment = normalizeEnvironmentName(rawEnv)
        }

        // domURL (`test.environmentOptions.{jsdom,happyDOM}.url` or Jest `testEnvironmentOptions.url`)
        if let envOpts = dict["environmentOptions"] as? [String: Any] {
            if let jsdomOpts = envOpts["jsdom"] as? [String: Any],
               let url = jsdomOpts["url"] as? String, !url.isEmpty
            {
                config.domURL = url
            } else if let happyOpts = (envOpts["happyDOM"] as? [String: Any]) ?? (envOpts["happyDom"] as? [String: Any]),
                      let url = happyOpts["url"] as? String, !url.isEmpty
            {
                config.domURL = url
            } else if let directUrl = envOpts["url"] as? String, !directUrl.isEmpty {
                config.domURL = directUrl
            }
        } else if let jestEnvOpts = dict["testEnvironmentOptions"] as? [String: Any],
                  let url = jestEnvOpts["url"] as? String, !url.isEmpty
        {
            config.domURL = url
        }

        // test.env
        if let rawEnvMap = dict["env"] as? [String: Any] {
            var parsedEnv: [String: String] = [:]
            for (k, v) in rawEnvMap {
                if let str = v as? String {
                    parsedEnv[k] = str
                } else if let num = v as? NSNumber {
                    if CFGetTypeID(num) == CFBooleanGetTypeID() {
                        parsedEnv[k] = num.boolValue ? "true" : "false"
                    } else {
                        parsedEnv[k] = num.stringValue
                    }
                }
            }
            config.env = parsedEnv
        }

        // timeout (`test.testTimeout` or Jest `testTimeout`)
        if let timeoutNum = dict["testTimeout"] as? NSNumber {
            let ms = timeoutNum.intValue
            if ms > 0 { config.testTimeoutMs = ms }
        }

        // setupFiles (`test.setupFiles` or Jest `setupFiles` + `setupFilesAfterEnv`)
        var rawSetupFiles: [String] = []
        for key in ["setupFiles", "setupFilesAfterEnv"] {
            if let arr = dict[key] as? [String] {
                rawSetupFiles.append(contentsOf: arr)
            } else if let single = dict[key] as? String {
                rawSetupFiles.append(single)
            }
        }
        var resolvedSetups: [String] = []
        for rawSetup in rawSetupFiles where !rawSetup.isEmpty {
            let expandedSetup = expandRootDir(rawSetup)
            switch sandbox.resolvePath(expandedSetup, relativeTo: effectiveRootDir) {
            case let .success(safe):
                resolvedSetups.append(safe)
            case let .failure(err):
                return .failure(err)
            }
        }
        config.setupFiles = resolvedSetups

        // include / exclude / testRegex
        if let inc = dict["include"] as? [String] {
            config.include = inc.map(expandRootDir)
        } else if let testMatch = dict["testMatch"] as? [String] {
            config.include = testMatch.map(expandRootDir)
        }
        if let exc = dict["exclude"] as? [String] {
            config.exclude = exc.map(expandRootDir)
        } else if let ignore = dict["testPathIgnorePatterns"] as? [String] {
            config.exclude = ignore.map(expandRootDir)
        }
        if let regexArr = dict["testRegex"] as? [String] {
            config.testRegex = regexArr.filter { !$0.isEmpty }
        } else if let singleRegex = dict["testRegex"] as? String, !singleRegex.isEmpty {
            config.testRegex = [singleRegex]
        }

        // alias (`resolve.alias`, `test.alias`, or Jest `moduleNameMapper`)
        var aliases: [String: String] = [:]
        if let resolveObj = rootDict["resolve"] as? [String: Any],
           let resolveAlias = resolveObj["alias"] as? [String: String]
        {
            for (k, v) in resolveAlias {
                switch resolveAliasTarget(v, configDir: configDir, sandbox: sandbox) {
                case let .success(safe):
                    aliases[k] = safe
                case let .failure(err):
                    return .failure(err)
                }
            }
        }
        if let testAlias = dict["alias"] as? [String: String] {
            for (k, v) in testAlias {
                switch resolveAliasTarget(v, configDir: configDir, sandbox: sandbox) {
                case let .success(safe):
                    aliases[k] = safe
                case let .failure(err):
                    return .failure(err)
                }
            }
        }
        if let mapper = dict["moduleNameMapper"] as? [String: String] {
            for (pattern, target) in mapper {
                let cleanKey = pattern
                    .replacingOccurrences(of: "^", with: "")
                    .replacingOccurrences(of: "(.*)$", with: "*")
                    .replacingOccurrences(of: "$", with: "")
                let cleanTarget = expandRootDir(target)
                    .replacingOccurrences(of: "$1", with: "*")
                switch resolveAliasTarget(cleanTarget, configDir: configDir, sandbox: sandbox) {
                case let .success(safe):
                    aliases[cleanKey] = safe
                case let .failure(err):
                    return .failure(err)
                }
            }
        }
        config.alias = aliases

        return .success(config)
    }

    private static func resolveAliasTarget(
        _ raw: String,
        configDir: String,
        sandbox: SandboxPolicy
    ) -> Result<String, Error> {
        if raw == "." || raw == ".." || raw.hasPrefix("./") || raw.hasPrefix("../") || raw.hasPrefix("/") {
            switch sandbox.resolvePath(raw, relativeTo: configDir) {
            case let .success(safe):
                return .success(safe)
            case let .failure(err):
                return .failure(err)
            }
        }
        return .success(raw)
    }

    // MARK: - Environment Docblock Parsing

    public static func normalizeEnvironmentName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "linkedom", "happy-dom", "jsdom", "dom":
            return lower == "dom" ? "linkedom" : lower
        case "node", "bun":
            return "node"
        default:
            return lower
        }
    }

    /// Parses `@vitest-environment <env>` or `@jest-environment <env>` from the top docblock/comments of a file.
    public static func parseEnvironmentDocblock(inFileAt path: String) -> String? {
        guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        return parseEnvironmentDocblock(inSource: source)
    }

    public static func parseEnvironmentDocblock(inSource source: String) -> String? {
        let prefix = String(source.prefix(4096))
        let pattern = #"@(?:vitest|jest)-environment\s+([A-Za-z0-9_-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = prefix as NSString
        guard let match = regex.firstMatch(in: prefix, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2
        else {
            return nil
        }
        let raw = ns.substring(with: match.range(at: 1))
        return normalizeEnvironmentName(raw)
    }

    // MARK: - Glob Matching

    public static func matchesGlobs(
        relativePath: String,
        include: [String],
        exclude: [String],
        additionalPaths: [String] = []
    ) -> Bool {
        let candidates = ([relativePath] + additionalPaths).map { $0.replacingOccurrences(of: "\\", with: "/") }
        for exc in exclude where !exc.isEmpty {
            if candidates.contains(where: { globMatch(pattern: exc, path: $0) }) {
                return false
            }
        }
        if include.isEmpty {
            return true
        }
        return include.contains { inc in
            !inc.isEmpty && candidates.contains(where: { globMatch(pattern: inc, path: $0) })
        }
    }

    private static func globMatch(pattern: String, path: String) -> Bool {
        // Simple substring check for Jest-style regex strings or ignore fragments like "node_modules"
        if !pattern.contains("*") && !pattern.contains("?") && !pattern.contains("{") && !pattern.contains("[") {
            return path.contains(pattern)
        }
        var regexStr = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let c = pattern[i]
            if c == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    let afterDouble = pattern.index(after: next)
                    if afterDouble < pattern.endIndex && pattern[afterDouble] == "/" {
                        regexStr += "(?:.*/)?"
                        i = pattern.index(after: afterDouble)
                        continue
                    } else {
                        regexStr += ".*"
                        i = afterDouble
                        continue
                    }
                } else {
                    regexStr += "[^/]*"
                }
            } else if c == "?" {
                regexStr += "[^/]"
            } else if c == "[" {
                var j = pattern.index(after: i)
                var classBody = ""
                if j < pattern.endIndex && (pattern[j] == "!" || pattern[j] == "^") {
                    classBody += "^"
                    j = pattern.index(after: j)
                }
                var closed = false
                var firstInClass = true
                while j < pattern.endIndex {
                    let ch = pattern[j]
                    if ch == "]" && !firstInClass {
                        closed = true
                        break
                    }
                    firstInClass = false
                    if ch == "\\" {
                        let next = pattern.index(after: j)
                        if next < pattern.endIndex {
                            classBody += "\\\(pattern[next])"
                            j = pattern.index(after: next)
                            continue
                        }
                        classBody += "\\\\"
                    } else if ch != "/" {
                        classBody += String(ch)
                    }
                    j = pattern.index(after: j)
                }
                if closed && !classBody.isEmpty && classBody != "^" {
                    regexStr += "[\(classBody)]"
                    i = pattern.index(after: j)
                    continue
                }
                regexStr += "\\["
            } else if c == "{" {
                if let close = pattern[i...].firstIndex(of: "}") {
                    let inner = pattern[pattern.index(after: i)..<close]
                    let alts = inner.split(separator: ",").map { NSRegularExpression.escapedPattern(for: String($0)) }
                    regexStr += "(?:\(alts.joined(separator: "|")))"
                    i = pattern.index(after: close)
                    continue
                }
                regexStr += "\\{"
            } else {
                regexStr += NSRegularExpression.escapedPattern(for: String(c))
            }
            i = pattern.index(after: i)
        }
        regexStr += "$"
        guard let regex = try? NSRegularExpression(pattern: regexStr) else {
            return false
        }
        let ns = path as NSString
        return regex.firstMatch(in: path, range: NSRange(location: 0, length: ns.length)) != nil
    }
}
