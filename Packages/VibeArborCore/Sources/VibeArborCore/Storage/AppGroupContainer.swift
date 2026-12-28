import Darwin
import Foundation

/// Resolves and initializes the shared App Group container and internal `.noindex` workspace layout.
public struct AppGroupContainer: Sendable {
    public static let defaultAppGroupIdentifier = "group.app.vibearbor.ios"

    /// Resolved subdirectories created under `VibeArborInternal.noindex`.
    public struct LayoutURLs: Sendable, Equatable {
        public let internalRoot: URL
        public let bunInstallCache: URL
        public let bunPrebundledShims: URL
        public let repos: URL
        public let worktrees: URL
        public let db: URL
        public let run: URL

        public var allDirectories: [URL] {
            [
                internalRoot,
                bunInstallCache,
                bunPrebundledShims,
                repos,
                worktrees,
                db,
                run,
            ]
        }
    }

    public enum ProbeError: Error, LocalizedError, Sendable {
        case clonefileFailed(errnoCode: Int32, message: String)
        case verificationMismatch

        public var errorDescription: String? {
            switch self {
            case let .clonefileFailed(errnoCode, message):
                return "clonefile() failed with errno \(errnoCode): \(message)"
            case .verificationMismatch:
                return "Cloned APFS file contents did not match source payload."
            }
        }
    }

    public let appGroupIdentifier: String
    public let rootURL: URL
    public let isUsingFallback: Bool

    /// Resolves the App Group container for `appGroupIdentifier`, falling back to `Library` when unavailable.
    public init(
        appGroupIdentifier: String = AppGroupContainer.defaultAppGroupIdentifier,
        fileManager: FileManager = .default,
        containerURLProvider: ((String) -> URL?)? = nil
    ) {
        self.appGroupIdentifier = appGroupIdentifier
        let resolvedURL = containerURLProvider?(appGroupIdentifier)
            ?? (containerURLProvider == nil
                ? fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
                : nil)

        if let groupURL = resolvedURL {
            self.rootURL = groupURL
            self.isUsingFallback = false
        } else {
            let libraryURL = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.rootURL = libraryURL
            self.isUsingFallback = true
        }
    }

    /// Explicit root initializer primarily intended for isolated unit tests.
    public init(
        rootURL: URL,
        appGroupIdentifier: String = AppGroupContainer.defaultAppGroupIdentifier,
        isUsingFallback: Bool = false
    ) {
        self.appGroupIdentifier = appGroupIdentifier
        self.rootURL = rootURL
        self.isUsingFallback = isUsingFallback
    }

    /// Computes expected `.noindex` directory URLs without modifying the filesystem.
    public func layoutURLs() -> LayoutURLs {
        let internalRoot = rootURL.appendingPathComponent("VibeArborInternal.noindex", isDirectory: true)
        let bunRoot = internalRoot.appendingPathComponent("bun", isDirectory: true)
        return LayoutURLs(
            internalRoot: internalRoot,
            bunInstallCache: bunRoot
                .appendingPathComponent("install", isDirectory: true)
                .appendingPathComponent("cache", isDirectory: true),
            bunPrebundledShims: bunRoot.appendingPathComponent("prebundled-shims", isDirectory: true),
            repos: internalRoot.appendingPathComponent("repos", isDirectory: true),
            worktrees: internalRoot.appendingPathComponent("worktrees", isDirectory: true),
            db: internalRoot.appendingPathComponent("db", isDirectory: true),
            run: internalRoot.appendingPathComponent("run", isDirectory: true)
        )
    }

    /// Creates `VibeArborInternal.noindex/{bun/install/cache,bun/prebundled-shims,repos,worktrees,db,run}`.
    @discardableResult
    public func prepareDirectoryLayout() throws -> LayoutURLs {
        let layout = layoutURLs()
        let fileManager = FileManager.default
        for directory in layout.allDirectories {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return layout
    }

    /// Verifies APFS copy-on-write `clonefile()` inside `VibeArborInternal.noindex/run`.
    public func testAPFSClonefile() -> Result<Bool, Error> {
        do {
            let layout = try prepareDirectoryLayout()
            let fileManager = FileManager.default
            let token = UUID().uuidString
            let sourceURL = layout.run.appendingPathComponent("cow-probe-src-\(token).tmp", isDirectory: false)
            let destinationURL = layout.run.appendingPathComponent("cow-probe-dst-\(token).tmp", isDirectory: false)

            defer {
                try? fileManager.removeItem(at: sourceURL)
                try? fileManager.removeItem(at: destinationURL)
            }

            let payload = Data("vibearbor-apfs-clonefile-probe:\(token)".utf8)
            try payload.write(to: sourceURL, options: .atomic)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }

            let cloneStatus = sourceURL.path.withCString { srcPath in
                destinationURL.path.withCString { dstPath in
                    Darwin.clonefile(srcPath, dstPath, 0)
                }
            }

            guard cloneStatus == 0 else {
                let code = errno
                let message = String(cString: strerror(code))
                return .failure(ProbeError.clonefileFailed(errnoCode: code, message: message))
            }

            let clonedData = try Data(contentsOf: destinationURL)
            guard clonedData == payload else {
                return .failure(ProbeError.verificationMismatch)
            }

            return .success(true)
        } catch {
            return .failure(error)
        }
    }
}

public enum WorkspaceNameValidationError: Error, LocalizedError, Sendable, Equatable {
    case emptyName(kind: String)
    case invalidCharacters(kind: String, name: String)
    case escapesSandboxDirectory(resolvedPath: String, baseDirectory: String)

    public var errorDescription: String? {
        switch self {
        case let .emptyName(kind):
            return "The \(kind) cannot be empty."
        case let .invalidCharacters(kind, name):
            return "Invalid \(kind) '\(name)': must not contain '/', '\\', '..', '.', NUL, or control characters."
        case let .escapesSandboxDirectory(resolvedPath, baseDirectory):
            return "Resolved path '\(resolvedPath)' escapes allowed directory '\(baseDirectory)'."
        }
    }
}

/// Validates repository/worktree directory names and verifies resolved URLs stay within their sandbox directory.
public enum WorkspacePathValidator {
    public static func validateDirectoryComponent(
        _ rawName: String,
        kind: String = "directory name"
    ) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceNameValidationError.emptyName(kind: kind)
        }
        guard trimmed != ".", trimmed != ".." else {
            throw WorkspaceNameValidationError.invalidCharacters(kind: kind, name: trimmed)
        }
        if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("\0") {
            throw WorkspaceNameValidationError.invalidCharacters(kind: kind, name: trimmed)
        }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw WorkspaceNameValidationError.invalidCharacters(kind: kind, name: trimmed)
        }
        return trimmed
    }

    public static func resolveValidatedChildDirectory(
        named rawName: String,
        inside baseDirectoryURL: URL,
        kind: String = "directory name"
    ) throws -> URL {
        let cleanName = try validateDirectoryComponent(rawName, kind: kind)
        let baseStandardized = baseDirectoryURL.standardizedFileURL
        let basePrefix = baseStandardized.path.hasSuffix("/")
            ? baseStandardized.path
            : baseStandardized.path + "/"
        let candidate = baseStandardized
            .appendingPathComponent(cleanName, isDirectory: true)
            .standardizedFileURL

        guard candidate.path.hasPrefix(basePrefix) else {
            throw WorkspaceNameValidationError.escapesSandboxDirectory(
                resolvedPath: candidate.path,
                baseDirectory: baseStandardized.path
            )
        }
        return candidate
    }

    /// Infers a validated repository folder name from HTTPS, `ssh://`, or SCP-style SSH (`git@host:org/repo.git`) clone URLs.
    public static func inferRepositoryName(from cloneURL: String) -> String? {
        var cleaned = cloneURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return nil
        }

        if let queryIndex = cleaned.firstIndex(of: "?") {
            cleaned = String(cleaned[..<queryIndex])
        }
        if let fragmentIndex = cleaned.firstIndex(of: "#") {
            cleaned = String(cleaned[..<fragmentIndex])
        }
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else {
            return nil
        }

        let rawPath: String
        if let schemeRange = cleaned.range(of: "://") {
            let afterScheme = String(cleaned[schemeRange.upperBound...])
            guard let slashIndex = afterScheme.firstIndex(of: "/") else {
                return nil
            }
            rawPath = String(afterScheme[afterScheme.index(after: slashIndex)...])
        } else if let colonIndex = cleaned.firstIndex(of: ":") {
            rawPath = String(cleaned[cleaned.index(after: colonIndex)...])
        } else if cleaned.contains("/") || cleaned.lowercased().hasSuffix(".git") {
            rawPath = cleaned
        } else {
            return nil
        }

        var trimmedPath = rawPath
        while trimmedPath.hasSuffix("/") {
            trimmedPath.removeLast()
        }
        guard !trimmedPath.isEmpty else {
            return nil
        }

        var candidate = trimmedPath.split(separator: "/").last.map(String.init) ?? ""
        if candidate.lowercased().hasSuffix(".git") {
            candidate = String(candidate.dropLast(4))
        }
        guard !candidate.isEmpty,
              let decoded = candidate.removingPercentEncoding,
              !decoded.isEmpty else {
            return nil
        }
        return try? validateDirectoryComponent(decoded, kind: "folder name")
    }
}
