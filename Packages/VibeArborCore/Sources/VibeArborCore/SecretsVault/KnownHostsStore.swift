import Foundation
import VibeArborContracts

/// Manages SSH TOFU host-key entries persisted in `VibeArborInternal.noindex/db/known_hosts`.
public final class KnownHostsStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(appGroupContainer: AppGroupContainer = AppGroupContainer()) {
        self.fileURL = appGroupContainer.layoutURLs().db
            .appendingPathComponent("known_hosts", isDirectory: false)
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func listEntries() throws -> [KnownHostEntry] {
        try lock.withLock {
            try listEntriesUnlocked()
        }
    }

    public func removeEntry(_ entry: KnownHostEntry) throws {
        try lock.withLock {
            let fm = FileManager.default
            guard fm.fileExists(atPath: fileURL.path) else {
                return
            }
            let raw = try String(contentsOf: fileURL, encoding: .utf8)
            var keptLines: [String] = []

            for rawLine in raw.components(separatedBy: .newlines) {
                let cleanLine = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
                let trimmed = cleanLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    continue
                }
                if trimmed.hasPrefix("#") {
                    keptLines.append(cleanLine)
                    continue
                }
                guard let parsed = Self.parseLine(trimmed) else {
                    continue
                }
                if parsed.host.lowercased() == entry.host.lowercased() && parsed.fingerprint == entry.fingerprint {
                    continue
                }
                keptLines.append(cleanLine)
            }

            let output = keptLines.isEmpty ? "" : keptLines.joined(separator: "\n") + "\n"
            let directory = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(output.utf8).write(to: fileURL, options: .atomic)
        }
    }

    public func clearAll() throws {
        try lock.withLock {
            let fm = FileManager.default
            guard fm.fileExists(atPath: fileURL.path) else {
                return
            }
            try fm.removeItem(at: fileURL)
        }
    }

    // MARK: - Private

    private func listEntriesUnlocked() throws -> [KnownHostEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            return []
        }
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        var entries: [KnownHostEntry] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if let entry = Self.parseLine(trimmed) {
                entries.append(entry)
            }
        }
        return entries
    }

    private static func parseLine(_ trimmedLine: String) -> KnownHostEntry? {
        let parts = trimmedLine.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2 else {
            return nil
        }
        return KnownHostEntry(host: String(parts[0]), fingerprint: String(parts[1]))
    }
}
