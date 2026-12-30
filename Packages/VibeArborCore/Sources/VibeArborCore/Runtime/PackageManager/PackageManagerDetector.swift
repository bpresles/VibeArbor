import Foundation

/// Detects the active package manager (`bun`, `npm`, or `pnpm`) for a workspace root.
public enum PackageManagerDetector: Sendable {
    /// Detects the workspace package manager according to M17 precedence:
    /// 1. `package.json` `"packageManager"` field (e.g. `"pnpm@12.31.0+sha512..."`, `"npm@12.2.3"`, `"bun@1.5.0"`).
    /// 2. Regular lockfile / workspace config presence (`pnpm-lock.yaml` / `pnpm-workspace.yaml` -> `.pnpm`,
    ///    `bun.lock` / `bun.lockb` -> `.bun`, `package-lock.json` -> `.npm`).
    /// 3. Default -> `.bun`.
    public static func detect(at rootPath: String) -> PackageManagerKind {
        guard !rootPath.isEmpty else { return .bun }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)

        // 1. Check `package.json` `"packageManager"` field
        let pkgJSONURL = rootURL.appendingPathComponent("package.json", isDirectory: false)
        if isRegularFile(at: pkgJSONURL.path),
           let data = try? Data(contentsOf: pkgJSONURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawPM = json["packageManager"] as? String
        {
            if let detected = parsePackageManagerField(rawPM) {
                return detected
            }
        }

        // 2. Check regular lockfile / workspace file presence
        if isRegularFile(at: rootURL.appendingPathComponent("pnpm-lock.yaml", isDirectory: false).path)
            || isRegularFile(at: rootURL.appendingPathComponent("pnpm-workspace.yaml", isDirectory: false).path)
        {
            return .pnpm
        }

        if isRegularFile(at: rootURL.appendingPathComponent("bun.lock", isDirectory: false).path)
            || isRegularFile(at: rootURL.appendingPathComponent("bun.lockb", isDirectory: false).path)
        {
            return .bun
        }

        if isRegularFile(at: rootURL.appendingPathComponent("package-lock.json", isDirectory: false).path) {
            return .npm
        }

        // 3. Default
        return .bun
    }

    private static func parsePackageManagerField(_ raw: String) -> PackageManagerKind? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefix: String
        if let atIdx = trimmed.firstIndex(of: "@") {
            prefix = String(trimmed[..<atIdx])
        } else {
            prefix = trimmed
        }
        switch prefix.lowercased() {
        case "pnpm":
            return .pnpm
        case "npm":
            return .npm
        case "bun":
            return .bun
        default:
            return nil
        }
    }

    private static func isRegularFile(at path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
