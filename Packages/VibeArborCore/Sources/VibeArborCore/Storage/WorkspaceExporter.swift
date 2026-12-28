import Darwin
import Foundation
import zlib

/// Errors raised while exporting a workspace into a portable `.zip` archive.
public enum WorkspaceExporterError: Error, LocalizedError, Sendable, Equatable {
    case workspaceNotFound(String)
    case workspaceNotDirectory(String)
    case sizeLimitExceeded(maxBytes: UInt64)
    case fileCountLimitExceeded(maxFiles: Int)
    case archiveTooLargeForZip32
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case let .workspaceNotFound(path):
            return "Workspace does not exist at path: \(path)"
        case let .workspaceNotDirectory(path):
            return "Workspace path is not a directory: \(path)"
        case let .sizeLimitExceeded(maxBytes):
            return "Workspace export exceeded maximum allowed size of \(maxBytes) bytes."
        case let .fileCountLimitExceeded(maxFiles):
            return "Workspace export exceeded maximum allowed file count of \(maxFiles)."
        case .archiveTooLargeForZip32:
            return "Workspace export exceeded the 4 GiB ZIP32 archive limit."
        case let .ioFailure(reason):
            return "Workspace export failed: \(reason)"
        }
    }
}

/// Pure Swift, zero-dependency ZIP (Method 0 / Store) workspace exporter for Read & Export Only recovery.
public struct WorkspaceExporter: Sendable {
    public static let defaultMaxTotalBytes: UInt64 = 512 * 1024 * 1024
    public static let defaultMaxFileCount: Int = 50_000

    private static let excludedNames: Set<String> = [
        "node_modules",
        ".bun",
        ".DS_Store",
        "db",
    ]

    private static let readChunkSize = 1_048_576 // 1 MiB

    public let maxTotalBytes: UInt64
    public let maxFileCount: Int

    public init(
        maxTotalBytes: UInt64 = WorkspaceExporter.defaultMaxTotalBytes,
        maxFileCount: Int = WorkspaceExporter.defaultMaxFileCount
    ) {
        self.maxTotalBytes = maxTotalBytes
        self.maxFileCount = maxFileCount
    }

    /// Exports `workspaceURL` into an uncompressed `.zip` archive inside `outputDirectory` (defaults to temp dir).
    /// Excludes `node_modules`, `.git/objects`, `.bun`, `.DS_Store`, `db`, and safely skips symlinks.
    public func exportWorkspaceToZIP(
        workspaceURL: URL,
        outputDirectory: URL? = nil
    ) throws -> URL {
        let fileManager = FileManager.default
        let standardizedWorkspace = workspaceURL.standardizedFileURL

        var rootStat = stat()
        if lstat(standardizedWorkspace.path, &rootStat) != 0 {
            throw WorkspaceExporterError.workspaceNotFound(standardizedWorkspace.path)
        }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw WorkspaceExporterError.workspaceNotDirectory(standardizedWorkspace.path)
        }

        let canonicalRoot = standardizedWorkspace.resolvingSymlinksInPath()
        let destinationDirectory = (outputDirectory ?? fileManager.temporaryDirectory).standardizedFileURL
        do {
            try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        } catch {
            throw WorkspaceExporterError.ioFailure("Unable to create output directory: \(error.localizedDescription)")
        }

        let baseName = Self.sanitizedArchiveBaseName(for: standardizedWorkspace)
        let archiveName = "\(baseName)-\(Self.timestampSlug()).zip"
        let archiveURL = destinationDirectory.appendingPathComponent(archiveName, isDirectory: false)

        if fileManager.fileExists(atPath: archiveURL.path) {
            try? fileManager.removeItem(at: archiveURL)
        }
        guard fileManager.createFile(atPath: archiveURL.path, contents: nil) else {
            throw WorkspaceExporterError.ioFailure("Unable to create archive at \(archiveURL.path)")
        }

        var completed = false
        defer {
            if !completed {
                try? fileManager.removeItem(at: archiveURL)
            }
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: archiveURL)
        } catch {
            throw WorkspaceExporterError.ioFailure("Unable to open archive for writing: \(error.localizedDescription)")
        }
        defer {
            try? handle.close()
        }

        let files = try collectExportableFiles(rootURL: canonicalRoot)
        var centralRecords: [CentralDirectoryRecord] = []
        centralRecords.reserveCapacity(files.count)

        var currentOffset: UInt64 = 0

        for entry in files {
            let pathBytes = Data(entry.relativePath.utf8)
            guard pathBytes.count <= Int(UInt16.max) else {
                throw WorkspaceExporterError.ioFailure("Path exceeds ZIP filename length limit: \(entry.relativePath)")
            }
            guard entry.sizeBytes <= UInt64(UInt32.max), currentOffset <= UInt64(UInt32.max) else {
                throw WorkspaceExporterError.archiveTooLargeForZip32
            }

            let localHeaderOffset = UInt32(currentOffset)
            let headerData = Self.makeLocalFileHeader(
                fileNameData: pathBytes,
                dosTime: entry.dosTime,
                dosDate: entry.dosDate,
                crc32: 0,
                size: UInt32(entry.sizeBytes)
            )
            try Self.writeAll(headerData, to: handle)

            let payloadOffset = currentOffset + UInt64(headerData.count)
            let computedCRC = try Self.streamFileContents(
                from: entry.fileURL,
                expectedSize: entry.sizeBytes,
                to: handle
            )

            // Patch CRC-32 at offset +14 inside the Local File Header.
            let crcData = Self.littleEndianBytes(computedCRC)
            try Self.seek(handle, to: currentOffset + 14)
            try Self.writeAll(crcData, to: handle)

            let nextOffset = payloadOffset + entry.sizeBytes
            guard nextOffset <= UInt64(UInt32.max) else {
                throw WorkspaceExporterError.archiveTooLargeForZip32
            }
            try Self.seek(handle, to: nextOffset)
            currentOffset = nextOffset

            centralRecords.append(
                CentralDirectoryRecord(
                    fileNameData: pathBytes,
                    dosTime: entry.dosTime,
                    dosDate: entry.dosDate,
                    crc32: computedCRC,
                    size: UInt32(entry.sizeBytes),
                    posixMode: entry.posixMode,
                    localHeaderOffset: localHeaderOffset
                )
            )
        }

        guard currentOffset <= UInt64(UInt32.max), centralRecords.count <= Int(UInt16.max) else {
            throw WorkspaceExporterError.archiveTooLargeForZip32
        }

        let centralDirectoryOffset = UInt32(currentOffset)
        var centralDirectorySize: UInt64 = 0

        for record in centralRecords {
            let entryBytes = Self.makeCentralDirectoryHeader(record)
            try Self.writeAll(entryBytes, to: handle)
            centralDirectorySize += UInt64(entryBytes.count)
        }

        guard centralDirectorySize <= UInt64(UInt32.max),
              currentOffset + centralDirectorySize <= UInt64(UInt32.max)
        else {
            throw WorkspaceExporterError.archiveTooLargeForZip32
        }

        let eocd = Self.makeEndOfCentralDirectory(
            recordCount: UInt16(centralRecords.count),
            centralDirectorySize: UInt32(centralDirectorySize),
            centralDirectoryOffset: centralDirectoryOffset
        )
        try Self.writeAll(eocd, to: handle)
        try handle.synchronize()

        completed = true
        return archiveURL
    }

    // MARK: - Traversal & Filtering

    private struct ExportableFile {
        let fileURL: URL
        let relativePath: String
        let sizeBytes: UInt64
        let dosTime: UInt16
        let dosDate: UInt16
        let posixMode: UInt16
    }

    private func collectExportableFiles(rootURL: URL) throws -> [ExportableFile] {
        let fileManager = FileManager.default
        let rootPath = rootURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        var results: [ExportableFile] = []
        var totalBytes: UInt64 = 0
        var directoryQueue: [URL] = [rootURL]

        while !directoryQueue.isEmpty {
            let currentDir = directoryQueue.removeFirst()
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: currentDir,
                    includingPropertiesForKeys: nil,
                    options: []
                )
            } catch {
                throw WorkspaceExporterError.ioFailure(
                    "Unable to read directory \(currentDir.path): \(error.localizedDescription)"
                )
            }

            let sortedChildren = children.sorted { $0.lastPathComponent < $1.lastPathComponent }

            for childURL in sortedChildren {
                let name = childURL.lastPathComponent
                if Self.excludedNames.contains(name) {
                    continue
                }

                // Use lstat so symlinks are detected without following them.
                var entryStat = stat()
                guard lstat(childURL.path, &entryStat) == 0 else {
                    continue
                }

                let fileType = entryStat.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    // Safely skip symlinks (prevents escaping the workspace root or looping).
                    continue
                }

                // Verify resolved path stays strictly inside canonical workspace root.
                let resolvedPath = childURL.resolvingSymlinksInPath().path
                guard resolvedPath.hasPrefix(rootPrefix) else {
                    continue
                }

                let relativePath = String(resolvedPath.dropFirst(rootPrefix.count))
                if Self.isExcludedRelativePath(relativePath) {
                    continue
                }

                if fileType == S_IFDIR {
                    directoryQueue.append(childURL)
                } else if fileType == S_IFREG {
                    let fileSize = entryStat.st_size >= 0 ? UInt64(entryStat.st_size) : 0
                    guard results.count < maxFileCount else {
                        throw WorkspaceExporterError.fileCountLimitExceeded(maxFiles: maxFileCount)
                    }
                    guard totalBytes <= maxTotalBytes, fileSize <= maxTotalBytes - totalBytes else {
                        throw WorkspaceExporterError.sizeLimitExceeded(maxBytes: maxTotalBytes)
                    }

                    totalBytes += fileSize
                    let modDate = Date(timeIntervalSince1970: TimeInterval(entryStat.st_mtimespec.tv_sec))
                    let (dosTime, dosDate) = Self.dosTimestamp(from: modDate)
                    let posixMode = UInt16(entryStat.st_mode)

                    results.append(
                        ExportableFile(
                            fileURL: childURL,
                            relativePath: relativePath,
                            sizeBytes: fileSize,
                            dosTime: dosTime,
                            dosDate: dosDate,
                            posixMode: posixMode
                        )
                    )
                }
            }
        }

        return results.sorted { $0.relativePath < $1.relativePath }
    }

    private static func isExcludedRelativePath(_ relativePath: String) -> Bool {
        if relativePath == ".git/objects" || relativePath.hasPrefix(".git/objects/") {
            return true
        }
        let components = relativePath.split(separator: "/").map(String.init)
        return components.contains(where: { excludedNames.contains($0) })
    }

    // MARK: - ZIP Binary Format Helpers

    private struct CentralDirectoryRecord {
        let fileNameData: Data
        let dosTime: UInt16
        let dosDate: UInt16
        let crc32: UInt32
        let size: UInt32
        let posixMode: UInt16
        let localHeaderOffset: UInt32
    }

    private static func makeLocalFileHeader(
        fileNameData: Data,
        dosTime: UInt16,
        dosDate: UInt16,
        crc32: UInt32,
        size: UInt32
    ) -> Data {
        var data = Data()
        data.reserveCapacity(30 + fileNameData.count)
        appendLE(UInt32(0x0403_4B50), to: &data) // PK\x03\x04
        appendLE(UInt16(20), to: &data)          // Version needed (2.0)
        appendLE(UInt16(0x0800), to: &data)      // UTF-8 filename flag
        appendLE(UInt16(0), to: &data)           // Compression method: 0 (Store)
        appendLE(dosTime, to: &data)
        appendLE(dosDate, to: &data)
        appendLE(crc32, to: &data)
        appendLE(size, to: &data)                // Compressed size
        appendLE(size, to: &data)                // Uncompressed size
        appendLE(UInt16(fileNameData.count), to: &data)
        appendLE(UInt16(0), to: &data)           // Extra field length
        data.append(fileNameData)
        return data
    }

    private static func makeCentralDirectoryHeader(_ record: CentralDirectoryRecord) -> Data {
        var data = Data()
        data.reserveCapacity(46 + record.fileNameData.count)
        appendLE(UInt32(0x0201_4B50), to: &data) // PK\x01\x02
        appendLE(UInt16(0x0314), to: &data)      // Version made by: Unix (3), spec 2.0 (20)
        appendLE(UInt16(20), to: &data)          // Version needed
        appendLE(UInt16(0x0800), to: &data)      // UTF-8 filename flag
        appendLE(UInt16(0), to: &data)           // Compression method: 0 (Store)
        appendLE(record.dosTime, to: &data)
        appendLE(record.dosDate, to: &data)
        appendLE(record.crc32, to: &data)
        appendLE(record.size, to: &data)         // Compressed size
        appendLE(record.size, to: &data)         // Uncompressed size
        appendLE(UInt16(record.fileNameData.count), to: &data)
        appendLE(UInt16(0), to: &data)           // Extra field length
        appendLE(UInt16(0), to: &data)           // File comment length
        appendLE(UInt16(0), to: &data)           // Disk number start
        appendLE(UInt16(0), to: &data)           // Internal file attributes
        appendLE(UInt32(record.posixMode) << 16, to: &data) // External file attributes
        appendLE(record.localHeaderOffset, to: &data)
        data.append(record.fileNameData)
        return data
    }

    private static func makeEndOfCentralDirectory(
        recordCount: UInt16,
        centralDirectorySize: UInt32,
        centralDirectoryOffset: UInt32
    ) -> Data {
        var data = Data()
        data.reserveCapacity(22)
        appendLE(UInt32(0x0605_4B50), to: &data) // PK\x05\x06
        appendLE(UInt16(0), to: &data)           // Number of this disk
        appendLE(UInt16(0), to: &data)           // Disk where central directory starts
        appendLE(recordCount, to: &data)
        appendLE(recordCount, to: &data)
        appendLE(centralDirectorySize, to: &data)
        appendLE(centralDirectoryOffset, to: &data)
        appendLE(UInt16(0), to: &data)           // Comment length
        return data
    }

    private static func streamFileContents(
        from sourceURL: URL,
        expectedSize: UInt64,
        to outputHandle: FileHandle
    ) throws -> UInt32 {
        var crc = zlib.crc32(0, nil, 0)
        guard expectedSize > 0 else {
            return UInt32(crc & 0xFFFF_FFFF)
        }

        let inputHandle: FileHandle
        do {
            inputHandle = try FileHandle(forReadingFrom: sourceURL)
        } catch {
            throw WorkspaceExporterError.ioFailure(
                "Unable to read file \(sourceURL.path): \(error.localizedDescription)"
            )
        }
        defer {
            try? inputHandle.close()
        }

        var remaining = expectedSize
        while remaining > 0 {
            let chunkLimit = Int(min(remaining, UInt64(readChunkSize)))
            let chunk: Data
            do {
                chunk = try inputHandle.read(upToCount: chunkLimit) ?? Data()
            } catch {
                throw WorkspaceExporterError.ioFailure(
                    "Failed reading \(sourceURL.path): \(error.localizedDescription)"
                )
            }
            if chunk.isEmpty {
                break
            }

            chunk.withUnsafeBytes { rawBuffer in
                if let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress {
                    crc = zlib.crc32(crc, base, zlib.uInt(chunk.count))
                }
            }

            try writeAll(chunk, to: outputHandle)
            remaining -= UInt64(chunk.count)
        }

        return UInt32(crc & 0xFFFF_FFFF)
    }

    private static func writeAll(_ data: Data, to handle: FileHandle) throws {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw WorkspaceExporterError.ioFailure("Failed writing archive: \(error.localizedDescription)")
        }
    }

    private static func seek(_ handle: FileHandle, to offset: UInt64) throws {
        do {
            try handle.seek(toOffset: offset)
        } catch {
            throw WorkspaceExporterError.ioFailure("Failed seeking archive: \(error.localizedDescription)")
        }
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var data = Data()
        appendLE(value, to: &data)
        return data
    }

    private static func dosTimestamp(from date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)

        let year = max(1980, min(2107, components.year ?? 1980))
        let month = max(1, min(12, components.month ?? 1))
        let day = max(1, min(31, components.day ?? 1))
        let hour = max(0, min(23, components.hour ?? 0))
        let minute = max(0, min(59, components.minute ?? 0))
        let second = max(0, min(59, components.second ?? 0))

        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func sanitizedArchiveBaseName(for workspaceURL: URL) -> String {
        let raw = workspaceURL.lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "workspace-export" : collapsed
    }

    private static func timestampSlug() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        return "\(stamp)-\(UUID().uuidString.prefix(6))"
    }
}
