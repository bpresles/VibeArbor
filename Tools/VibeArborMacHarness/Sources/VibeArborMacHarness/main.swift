import Darwin
import Foundation
import VibeArborContracts
import VibeArborCore

@main
struct VibeArborMacCLI {
    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        var cwd = FileManager.default.currentDirectoryPath
        var sandboxRoot: String?
        var stream = false
        var iosStrict = false
        var toolingDir: String?
        var cmdArgs: [String] = []

        var i = 0
        while i < rawArgs.count {
            let arg = rawArgs[i]
            if arg == "--" {
                cmdArgs = Array(rawArgs.dropFirst(i + 1))
                break
            } else if arg == "--cwd", i + 1 < rawArgs.count {
                cwd = rawArgs[i + 1]
                i += 2
            } else if arg.hasPrefix("--cwd=") {
                cwd = String(arg.dropFirst("--cwd=".count))
                i += 1
            } else if arg == "--sandbox", i + 1 < rawArgs.count {
                sandboxRoot = rawArgs[i + 1]
                i += 2
            } else if arg.hasPrefix("--sandbox=") {
                sandboxRoot = String(arg.dropFirst("--sandbox=".count))
                i += 1
            } else if arg == "--tooling-dir", i + 1 < rawArgs.count {
                toolingDir = rawArgs[i + 1]
                i += 2
            } else if arg.hasPrefix("--tooling-dir=") {
                toolingDir = String(arg.dropFirst("--tooling-dir=".count))
                i += 1
            } else if arg == "--stream" {
                stream = true
                i += 1
            } else if arg == "--ios-strict" {
                iosStrict = true
                i += 1
            } else if arg == "--help" || arg == "-h" {
                fputs(
                    "usage: vibearbor-mac [--cwd <dir>] [--sandbox <root>] [--stream] [--ios-strict] [--tooling-dir <path>] -- <cmd> [args...]\n",
                    stderr
                )
                Darwin.exit(0)
            } else {
                cmdArgs = Array(rawArgs.dropFirst(i))
                break
            }
        }

        guard !cmdArgs.isEmpty else {
            fputs("vibearbor-mac: missing command after --\n", stderr)
            Darwin.exit(1)
        }

        let resolvedCwd = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let resolvedSandbox = URL(fileURLWithPath: sandboxRoot ?? resolvedCwd).standardizedFileURL.path

        if iosStrict {
            setenv("VIBEARBOR_IOS_STRICT_JSC", "1", 1)
        }

        let defaultTooling = Self.locateDefaultToolingRuntimeDir()
        if let effectiveTooling = toolingDir ?? defaultTooling {
            setenv("VIBEARBOR_TOOLING_RUNTIME_DIR", effectiveTooling, 1)
        }

        let defaultBunRuntime = Self.locateDefaultBunRuntimeDir()

        var env = ProcessInfo.processInfo.environment
        env["VIBEARBOR_SANDBOX_ROOT"] = resolvedSandbox
        if let effectiveTooling = toolingDir ?? defaultTooling {
            env["VIBEARBOR_TOOLING_RUNTIME_DIR"] = effectiveTooling
        }

        let rustRuntime = RustRuntimeFFIAdapter()
        let rustBiome = RustBiomeFFIAdapter()

        let runtime = VibeArborJSRuntime(
            moduleCompiler: rustRuntime,
            archiveExtractor: rustRuntime,
            productionBundler: rustRuntime,
            candidateScanner: rustRuntime,
            biomeEngine: rustBiome,
            wasmEngine: rustRuntime,
            tailwindAssetsURL: defaultBunRuntime
        )

        let streamLock = NSLock()
        let streamCallback: (@Sendable (String) -> Void)?
        if stream {
            streamCallback = { chunk in
                streamLock.withLock {
                    if let data = chunk.data(using: .utf8) {
                        FileHandle.standardOutput.write(data)
                    }
                }
            }
        } else {
            streamCallback = nil
        }

        let result = await runtime.executeAsync(
            argv: cmdArgs,
            cwd: resolvedCwd,
            env: env,
            onStreamOutput: streamCallback
        )

        if !result.stdout.isEmpty, let data = result.stdout.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
        if !result.stderr.isEmpty, let data = result.stderr.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }

        Darwin.exit(result.exitCode)
    }

    private static func locateDefaultToolingRuntimeDir() -> String? {
        var current = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = current.appendingPathComponent("Native/build/ToolingRuntime", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("node26-polyfills.js").path) {
                return candidate.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private static func locateDefaultBunRuntimeDir() -> URL? {
        var current = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = current.appendingPathComponent("Native/build/BunRuntime", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("vite-client.js").path) {
                return candidate
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }
}
