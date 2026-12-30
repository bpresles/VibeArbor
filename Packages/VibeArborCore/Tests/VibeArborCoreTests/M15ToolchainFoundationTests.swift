import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

private final class M15RecordedInvocations: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [[String]] = []

    func append(_ argv: [String]) {
        lock.withLock {
            entries.append(argv)
        }
    }

    func snapshot() -> [[String]] {
        lock.withLock { entries }
    }
}

@Suite("M15 Toolchain Foundation, Shell Routing & Stubs")
struct M15ToolchainFoundationTests {
    private static let twelveNewCommands: [String] = [
        "npm", "pnpm", "pnpx",
        "vite", "vitest", "jest",
        "eslint", "biome", "prettier",
        "tsc", "rollup", "rolldown",
    ]

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. ToolchainRegistry

    @Test("ToolchainRegistry.descriptor(forCommand:) maps all 12 new commands to bunRuntime")
    func toolchainRegistryMapsAllTwelveCommands() {
        for command in Self.twelveNewCommands {
            #expect(
                ToolchainRegistry.descriptor(forCommand: command) == ToolchainRegistry.bunRuntime,
                "Expected bunRuntime descriptor for '\(command)'"
            )
            #expect(ToolchainRegistry.bunRuntime.exposedCommands.contains(command))
        }

        // Existing commands remain intact
        for existing in ["bun", "node", "bunx", "npx"] {
            #expect(ToolchainRegistry.descriptor(forCommand: existing) == ToolchainRegistry.bunRuntime)
        }
    }

    // MARK: - 2. CompositeExternalCommandRouter

    @Test("CompositeExternalCommandRouter routes all 12 new commands to streamingBunHandler with intact argv")
    func compositeRouterForwardsTwelveCommandsToStreamingBunHandler() async {
        let recorded = M15RecordedInvocations()
        let router = CompositeExternalCommandRouter(
            streamingBunHandler: { argv, _, _, _ in
                recorded.append(argv)
                return (0, argv.joined(separator: " "), "")
            }
        )

        let invocations: [[String]] = [
            ["npm", "install", "zod"],
            ["pnpm", "--version"],
            ["pnpx", "cowsay", "hi"],
            ["vite", "--port", "5173"],
            ["vitest", "run"],
            ["jest", "--runInBand"],
            ["eslint", "src"],
            ["biome", "check", "."],
            ["prettier", "--write", "src/index.ts"],
            ["tsc", "--noEmit"],
            ["rollup", "-c"],
            ["rolldown", "-c"],
        ]

        for argv in invocations {
            let result = await router.executeExternalCommand(
                argv: argv,
                cwd: "/tmp",
                stdin: nil,
                onStreamOutput: nil
            )
            #expect(result.exitCode == 0, "Router failed for \(argv)")
            #expect(result.stdout == argv.joined(separator: " "))
        }

        #expect(recorded.snapshot() == invocations)

        let unknown = await router.executeExternalCommand(argv: ["python3", "--version"], cwd: "/tmp", stdin: nil)
        #expect(unknown.exitCode == 127)
        #expect(unknown.stderr.contains("rolldown"))
    }

    // MARK: - 3. VibeArborJSRuntime M15 Stubs & `bun build`

    @Test("VibeArborJSRuntime returns exact M15 stub banners on empty/--version/-v and actionable errors otherwise")
    func jsRuntimeM15StubBannersAndErrors() async {
        let runtime = VibeArborJSRuntime()

        let expectedStubs: [(tool: String, banner: String, milestone: String, subcmd: String)] = [
            ("biome", "biome 2.6.12-vibearbor-m15-stub (engine in M20)\n", "M20", "check"),
            ("eslint", "eslint 10.17.0-vibearbor-m15-stub (engine in M20)\n", "M20", "src/"),
            ("prettier", "prettier 3.10.3-vibearbor-m15-stub (engine in M20)\n", "M20", "--check"),
        ]

        // M17, M18 & M19 graduated CLIs (`npm`, `pnpm`, `pnpx`, `rollup`, `rolldown`, `jest`) return real version banners
        for (tool, expectedVersion) in [
            ("npm", "12.2.3-vibearbor-jsc\n"),
            ("pnpm", "12.31.0-vibearbor-jsc\n"),
            ("pnpx", "12.31.0-vibearbor-jsc\n"),
            ("rollup", "rollup 4.x-vibearbor (rolldown 1.6.0)\n"),
            ("rolldown", "rolldown 1.6.0-vibearbor\n"),
            ("jest", "30.5.2-vibearbor-jsc\n"),
        ] {
            if tool != "jest" {
                let emptyRes = await runtime.executeAsync(argv: [tool], cwd: "/tmp", env: [:])
                #expect(emptyRes.exitCode == 0)
                #expect(emptyRes.stderr.isEmpty)
            } else {
                let emptyDir = try! makeTempDirectory(prefix: "m15-jest-empty")
                defer { try? FileManager.default.removeItem(at: emptyDir) }
                let passEmpty = await runtime.executeAsync(
                    argv: ["jest", "--passWithNoTests"],
                    cwd: emptyDir.path,
                    env: ["VIBEARBOR_SANDBOX_ROOT": emptyDir.path]
                )
                #expect(passEmpty.exitCode == 0)
            }
            let longVerRes = await runtime.executeAsync(argv: [tool, "--version"], cwd: "/tmp", env: [:])
            #expect(longVerRes.exitCode == 0)
            #expect(longVerRes.stdout == expectedVersion)
            let shortVerRes = await runtime.executeAsync(argv: [tool, "-v"], cwd: "/tmp", env: [:])
            #expect(shortVerRes.exitCode == 0)
            #expect(shortVerRes.stdout == expectedVersion)
        }

        for entry in expectedStubs {
            // Empty args
            let emptyRes = await runtime.executeAsync(argv: [entry.tool], cwd: "/tmp", env: [:])
            #expect(emptyRes.exitCode == 0, "\(entry.tool) empty args should exit 0")
            #expect(emptyRes.stdout == entry.banner)
            #expect(emptyRes.stderr.isEmpty)

            // --version
            let longVerRes = await runtime.executeAsync(argv: [entry.tool, "--version"], cwd: "/tmp", env: [:])
            #expect(longVerRes.exitCode == 0, "\(entry.tool) --version should exit 0")
            #expect(longVerRes.stdout == entry.banner)

            // -v
            let shortVerRes = await runtime.executeAsync(argv: [entry.tool, "-v"], cwd: "/tmp", env: [:])
            #expect(shortVerRes.exitCode == 0, "\(entry.tool) -v should exit 0")
            #expect(shortVerRes.stdout == entry.banner)

            // Non-version subcommand
            let subRes = await runtime.executeAsync(argv: [entry.tool, entry.subcmd], cwd: "/tmp", env: [:])
            #expect(subRes.exitCode == 1, "\(entry.tool) \(entry.subcmd) should exit 1")
            #expect(subRes.stderr.contains(entry.tool))
            #expect(subRes.stderr.contains(entry.milestone))
            #expect(!subRes.stderr.contains("unsupported subcommand"))
            #expect(!subRes.stderr.contains("command not found"))
        }

        // `bun build`, `rolldown`, and `rollup` graduated in M18 (require ProductionBundling when invoked without full FFI)
        let bunBuildRes = await runtime.executeAsync(argv: ["bun", "build", "src/index.ts"], cwd: "/tmp", env: [:])
        #expect(bunBuildRes.exitCode == 1)
        #expect(bunBuildRes.stderr.contains("VibeArborRuntimeFullFFI"))
        #expect(!bunBuildRes.stderr.contains("unsupported subcommand"))

        for bundlerTool in ["rollup", "rolldown"] {
            let subRes = await runtime.executeAsync(argv: [bundlerTool, "-i", "src/index.ts"], cwd: "/tmp", env: [:])
            #expect(subRes.exitCode == 1)
            #expect(subRes.stderr.contains("VibeArborRuntimeFullFFI"))
            #expect(!subRes.stderr.contains("unsupported subcommand"))
        }
    }

    // MARK: - 4. Existing Runtime Dispatch Intact

    @Test("Existing bun --version, node -e, vitest, and tsc dispatch remains intact")
    func existingRuntimeDispatchRemainsIntact() async throws {
        let root = try makeTempDirectory(prefix: "m15-existing-dispatch")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        {
          "compilerOptions": { "strict": true, "noEmit": true }
        }
        """.write(to: root.appendingPathComponent("tsconfig.json"), atomically: true, encoding: .utf8)

        try """
        import { describe, expect, test } from "bun:test";
        describe("m15", () => {
          test("math works", () => {
            expect(2 + 2).toBe(4);
          });
        });
        """.write(to: root.appendingPathComponent("sample.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let bunVersion = await runtime.executeAsync(argv: ["bun", "--version"], cwd: root.path, env: env)
        #expect(bunVersion.exitCode == 0)
        #expect(bunVersion.stdout.contains(VibeArborJSRuntime.runtimeVersion))

        let nodeEval = await runtime.executeAsync(
            argv: ["node", "-e", "console.log('node-ok-' + (1 + 2))"],
            cwd: root.path,
            env: env
        )
        #expect(nodeEval.exitCode == 0)
        #expect(nodeEval.stdout == "node-ok-3\n")

        let vitestRes = await runtime.executeAsync(
            argv: ["vitest", "run", "sample.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(vitestRes.exitCode == 0)

        let tscRes = await runtime.executeAsync(
            argv: ["tsc", "--noEmit"],
            cwd: root.path,
            env: env
        )
        #expect(tscRes.exitCode == 0)
    }

    // MARK: - 5. PackageScriptParser Integration

    @Test("PackageScriptParser parses M15 toolchain scripts as .jsRuntime without breaking unsupported tool checks")
    func packageScriptParserParsesM15ToolsAsJSRuntime() throws {
        let root = try makeTempDirectory(prefix: "m15-pkg-scripts")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        {
          "name": "m15-scripts",
          "scripts": {
            "s-npm": "npm install",
            "s-pnpm": "pnpm install --frozen-lockfile",
            "s-pnpx": "pnpx cowsay hello",
            "s-jest": "jest --runInBand",
            "s-eslint": "eslint src",
            "s-biome": "biome check .",
            "s-prettier": "prettier --check .",
            "s-rollup": "rollup -c",
            "s-rolldown": "rolldown -c",
            "s-bun-build": "bun build src/index.ts",
            "s-remotion": "npx remotion render"
          }
        }
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let expected: [(script: String, expectedArgvPrefix: [String])] = [
            ("s-npm", ["npm", "install"]),
            ("s-pnpm", ["pnpm", "install", "--frozen-lockfile"]),
            ("s-pnpx", ["pnpx", "cowsay", "hello"]),
            ("s-jest", ["jest", "--runInBand"]),
            ("s-eslint", ["eslint", "src"]),
            ("s-biome", ["biome", "check", "."]),
            ("s-prettier", ["prettier", "--check", "."]),
            ("s-rollup", ["rollup", "-c"]),
            ("s-rolldown", ["rolldown", "-c"]),
            ("s-bun-build", ["bun", "build", "src/index.ts"]),
        ]

        for entry in expected {
            let result = PackageScriptParser.parseScript(
                name: entry.script,
                cwd: root.path,
                env: [:],
                sandboxRoot: root.path
            )
            guard case let .success(plan) = result else {
                Issue.record("Failed to parse script \(entry.script)")
                continue
            }
            #expect(plan.steps.count == 1, "Expected 1 step for \(entry.script)")
            if case let .jsRuntime(argv, _, _) = plan.steps[0] {
                #expect(argv == entry.expectedArgvPrefix, "Unexpected argv for \(entry.script): \(argv)")
            } else {
                Issue.record("Expected .jsRuntime step for \(entry.script), got \(plan.steps[0])")
            }
        }

        // Unsupported tools remain untouched
        let remotionResult = PackageScriptParser.parseScript(
            name: "s-remotion",
            cwd: root.path,
            env: [:],
            sandboxRoot: root.path
        )
        guard case let .success(remotionPlan) = remotionResult else {
            Issue.record("Expected remotion script to parse")
            return
        }
        if case let .unsupportedTool(tool, _) = remotionPlan.steps.first {
            #expect(tool == "remotion")
        } else {
            Issue.record("Expected .unsupportedTool for remotion")
        }
    }

    // MARK: - 6. Edge Cases: `bun --cwd build` vs `run`, `npm`/`pnpm run`, Uppercase & Path-Prefixed Invocations

    @Test("VibeArborJSRuntime distinguishes bun --cwd build from bun/npm/pnpm run build and handles uppercase/path-prefixed invocations")
    func jsRuntimeAndRouterEdgeCases() async throws {
        let root = try makeTempDirectory(prefix: "m15-edge-cases")
        defer { try? FileManager.default.removeItem(at: root) }

        let subDir = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        try #"""
        {
          "name": "edge-app",
          "scripts": {
            "build": "node -e \"console.log('script-build-ok')\""
          }
        }
        """#.write(to: subDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        // 1. `bun --cwd app build` routes to bun build usage (exit 1 without entry), whereas `bun run build` in app/ runs package.json script (exit 0)
        let bunCwdBuild = await runtime.executeAsync(
            argv: ["bun", "--cwd", "app", "build"],
            cwd: root.path,
            env: env
        )
        #expect(bunCwdBuild.exitCode == 1)
        #expect(bunCwdBuild.stderr.contains("bun build"))

        let bunRunBuild = await runtime.executeAsync(
            argv: ["bun", "run", "build"],
            cwd: subDir.path,
            env: env
        )
        #expect(bunRunBuild.exitCode == 0)
        #expect(bunRunBuild.stdout == "script-build-ok\n")

        // 2. `npm run build` and `pnpm run build` execute package.json script cleanly
        let npmRunBuild = await runtime.executeAsync(
            argv: ["npm", "run", "build"],
            cwd: subDir.path,
            env: env
        )
        #expect(npmRunBuild.exitCode == 0)
        #expect(npmRunBuild.stdout == "script-build-ok\n")

        let pnpmRunBuild = await runtime.executeAsync(
            argv: ["pnpm", "run", "build"],
            cwd: subDir.path,
            env: env
        )
        #expect(pnpmRunBuild.exitCode == 0)
        #expect(pnpmRunBuild.stdout == "script-build-ok\n")

        // 3. Uppercase and path-prefixed invocations in VibeArborJSRuntime
        let upperNpm = await runtime.executeAsync(argv: ["NPM", "--version"], cwd: root.path, env: env)
        #expect(upperNpm.exitCode == 0)
        #expect(upperNpm.stdout == "12.2.3-vibearbor-jsc\n")

        let pathNpm = await runtime.executeAsync(argv: ["/usr/local/bin/npm", "-v"], cwd: root.path, env: env)
        #expect(pathNpm.exitCode == 0)
        #expect(pathNpm.stdout == "12.2.3-vibearbor-jsc\n")

        let bunUpperBuild = await runtime.executeAsync(argv: ["bun", "BUILD"], cwd: root.path, env: env)
        #expect(bunUpperBuild.exitCode == 1)
        #expect(bunUpperBuild.stderr.contains("bun build"))

        let bunUpperEslint = await runtime.executeAsync(argv: ["bun", "ESLINT", "--version"], cwd: root.path, env: env)
        #expect(bunUpperEslint.exitCode == 0)
        #expect(bunUpperEslint.stdout == "eslint 10.17.0-vibearbor-m15-stub (engine in M20)\n")

        // 4. Uppercase and path-prefixed invocations in CompositeExternalCommandRouter
        let recorded = M15RecordedInvocations()
        let router = CompositeExternalCommandRouter(
            streamingBunHandler: { argv, _, _, _ in
                recorded.append(argv)
                return (0, argv.joined(separator: " "), "")
            }
        )
        let routerCalls: [[String]] = [
            ["NPM", "--version"],
            ["/usr/local/bin/npm", "-v"],
            ["bun", "BUILD"],
        ]
        for call in routerCalls {
            let res = await router.executeExternalCommand(argv: call, cwd: root.path, stdin: nil)
            #expect(res.exitCode == 0, "Router should forward \(call)")
        }
        #expect(recorded.snapshot() == [
            ["NPM", "--version"],
            ["/usr/local/bin/npm", "-v"],
            ["BUILD"],
        ])

        // 5. PackageScriptParser.parseCLI for `npm --version`, `npm install`, `npm run build`
        let parseNpmVersion = PackageScriptParser.parseCLI(
            argv: ["npm", "--version"],
            cwd: subDir.path,
            env: [:],
            sandboxRoot: root.path
        )
        guard case let .success(verPlan) = parseNpmVersion else {
            Issue.record("Expected npm --version parseCLI to succeed")
            return
        }
        #expect(verPlan.steps == [.jsRuntime(argv: ["npm", "--version"], cwd: try SandboxPolicy.normalize(subDir.path), env: verPlan.serverEnv)])

        let parseNpmInstall = PackageScriptParser.parseCLI(
            argv: ["npm", "install"],
            cwd: subDir.path,
            env: [:],
            sandboxRoot: root.path
        )
        guard case let .success(installPlan) = parseNpmInstall else {
            Issue.record("Expected npm install parseCLI to succeed")
            return
        }
        #expect(installPlan.steps == [.jsRuntime(argv: ["npm", "install"], cwd: try SandboxPolicy.normalize(subDir.path), env: installPlan.serverEnv)])

        let parseNpmRun = PackageScriptParser.parseCLI(
            argv: ["npm", "run", "build"],
            cwd: subDir.path,
            env: [:],
            sandboxRoot: root.path
        )
        guard case let .success(runPlan) = parseNpmRun else {
            Issue.record("Expected npm run build parseCLI to succeed")
            return
        }
        #expect(runPlan.steps == [.jsRuntime(argv: ["node", "-e", "console.log('script-build-ok')"], cwd: try SandboxPolicy.normalize(subDir.path), env: runPlan.serverEnv)])
    }
}
