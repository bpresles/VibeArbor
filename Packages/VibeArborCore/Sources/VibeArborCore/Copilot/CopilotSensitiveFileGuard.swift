import Foundation

/// Guard preventing inline code completion from sending contents of sensitive files
/// (environment files, private keys, keystores, credential stores) to external endpoints.
public enum CopilotSensitiveFileGuard: Sendable {
    private static let sensitiveExactNames: Set<String> = [
        ".env",
        ".envrc",
        ".pgpass",
        ".my.cnf",
        "id_rsa",
        "id_ed25519",
        "id_ed25519_sk",
        "id_ecdsa",
        "id_ecdsa_sk",
        "id_dsa",
        "credentials",
        "credentials.json",
        ".npmrc",
        ".pypirc",
        ".netrc",
        ".git-credentials",
        "known_hosts",
        "authorized_keys",
        "secrets.yaml",
        "secrets.yml",
        "secrets.json",
        "htpasswd",
        ".htpasswd",
    ]

    private static let sensitiveExtensions: Set<String> = [
        "pem",
        "key",
        "p8",
        "p12",
        "pfx",
        "jks",
        "keystore",
        "crt",
        "der",
        "kdbx",
        "mobileprovision",
    ]

    private static let sensitiveFilenameSubstrings: [String] = [
        "secret",
        "credential",
        "private_key",
        "private-key",
    ]

    /// Returns `true` when `path` identifies a sensitive file that should not be sent for Copilot completions.
    public static func isSensitiveFile(path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }

        if matchesSensitivePath(trimmed) {
            return true
        }

        if FileManager.default.fileExists(atPath: trimmed) {
            let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().path
            if resolved != trimmed && matchesSensitivePath(resolved) {
                return true
            }
        }
        return false
    }

    private static func matchesSensitivePath(_ rawPath: String) -> Bool {
        var segments: [String] = []
        for component in rawPath.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
            let lower = String(component).lowercased()
            if lower.isEmpty || lower == "." {
                continue
            }
            if lower == ".." {
                if !segments.isEmpty {
                    segments.removeLast()
                }
                continue
            }
            segments.append(lower)
        }

        guard let filename = segments.last else {
            return false
        }

        if segments.dropLast().contains(".ssh") {
            return true
        }

        if sensitiveExactNames.contains(filename) {
            return true
        }

        if filename.hasPrefix(".env.") {
            return true
        }

        if let dotIndex = filename.lastIndex(of: "."),
           dotIndex < filename.index(before: filename.endIndex) {
            let ext = String(filename[filename.index(after: dotIndex)...])
            if sensitiveExtensions.contains(ext) {
                return true
            }
        }

        for substring in sensitiveFilenameSubstrings where filename.contains(substring) {
            return true
        }

        return false
    }
}
