import Foundation

/// Supported JavaScript/TypeScript package managers in VibeArbor.
public enum PackageManagerKind: String, Sendable, CaseIterable, Codable {
    case bun
    case npm
    case pnpm

    /// Default install command for this package manager.
    public var installCommand: String {
        switch self {
        case .bun:
            return "bun install"
        case .npm:
            return "npm install"
        case .pnpm:
            return "pnpm install"
        }
    }

    /// Command prefix used to execute `package.json` scripts.
    public var runPrefix: String {
        switch self {
        case .bun:
            return "bun run"
        case .npm:
            return "npm run"
        case .pnpm:
            return "pnpm run"
        }
    }

    /// Canonical lockfile filename for this package manager.
    public var lockfileName: String {
        switch self {
        case .bun:
            return "bun.lock"
        case .npm:
            return "package-lock.json"
        case .pnpm:
            return "pnpm-lock.yaml"
        }
    }
}
