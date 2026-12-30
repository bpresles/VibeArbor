import Foundation
import VibeArborContracts

/// Central registry of MVP and post-MVP toolchains exposed to the VibeArbor IDE and internal CLI router.
public enum ToolchainRegistry {
    public static let bunRuntime = ToolchainDescriptor(
        id: "bun-1.5-jsc-ios",
        version: "1.5.0-vibearbor-jsc",
        exposedCommands: [
            "bun", "node", "bunx", "npx",
            "npm", "pnpm", "pnpx",
            "vite", "vitest", "jest",
            "eslint", "biome", "prettier",
            "tsc", "rollup", "rolldown",
        ],
        backend: .extensionWorker(.bun)
    )

    public static let shell = ToolchainDescriptor(
        id: "vibearbor-shell",
        version: "0.1.0",
        exposedCommands: [
            "sh", "rg", "jq", "ls", "cat", "head", "tail", "wc",
            "grep", "find", "sed", "pwd", "echo", "mkdir", "rm",
            "cp", "mv", "touch", "env", "which",
        ],
        backend: .inProcessBuiltin
    )

    public static let git = ToolchainDescriptor(
        id: "vibearbor-git",
        version: "0.1.0",
        exposedCommands: ["git"],
        backend: .extensionWorker(.git)
    )

    public static let ompAgent = ToolchainDescriptor(
        id: "omp",
        version: "0.1.0",
        exposedCommands: ["omp"],
        backend: .extensionWorker(.agent)
    )

    public static let wasiHost = ToolchainDescriptor(
        id: "wasi-host",
        version: "preview1-webkit",
        exposedCommands: ["wasm"],
        backend: .wasiWebKitWorker
    )

    public static let rustWASIPlaceholder = ToolchainDescriptor(
        id: "rust-wasi-v2",
        version: "post-mvp",
        exposedCommands: ["cargo", "rustc", "rustup", "rust-analyzer"],
        backend: .wasiWebKitWorker
    )

    /// Toolchains actively supported in the MVP release.
    public static func mvpToolchains() -> [ToolchainDescriptor] {
        [
            bunRuntime,
            shell,
            git,
            ompAgent,
            wasiHost,
        ]
    }

    /// All registered toolchains including post-MVP WASI slots.
    public static func allRegisteredToolchains() -> [ToolchainDescriptor] {
        mvpToolchains() + [rustWASIPlaceholder]
    }

    /// Resolves the registered toolchain responsible for a command name.
    public static func descriptor(forCommand command: String) -> ToolchainDescriptor? {
        allRegisteredToolchains().first { $0.exposedCommands.contains(command) }
    }
}
