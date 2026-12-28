import Darwin
import ExtensionFoundation
import Foundation
import os
import Security
import VibeArborContracts
import VibeArborGitFFI

@main
struct GitCommandWorkerExtension: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "app.vibearbor.ios", name: "git-worker")
    }

    private let service = GitWorkerXPCService()

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { [service] connection in
            connection.exportedInterface = makeGitWorkerXPCInterface()
            connection.exportedObject = service
            connection.resume()
            return true
        }
    }
}

/// Out-of-process XPC service bridging `VAGitWorkerXPCProtocol` calls to `VibeArborGitFFI`.
final class GitWorkerXPCService: NSObject, GitWorkerXPCProtocol, @unchecked Sendable {
    override init() {
        super.init()
        Self.configureKnownHostsPath()
    }

    private static func configureKnownHostsPath() {
        let fm = FileManager.default
        let baseURL = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.app.vibearbor.ios")
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dbDir = baseURL
            .appendingPathComponent("VibeArborInternal.noindex", isDirectory: true)
            .appendingPathComponent("db", isDirectory: true)
        try? fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let knownHostsURL = dbDir.appendingPathComponent("known_hosts", isDirectory: false)
        setenv("VIBEARBOR_SSH_KNOWN_HOSTS", knownHostsURL.path, 1)
    }

    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void) {
        let version = String(cString: vibearbor_git_version())
        let availableMemory = UInt64(os_proc_available_memory())
        let pid = getpid()
        reply(version, availableMemory, pid)
    }

    func runGitCLI(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String?,
        sshPublicKey: String?,
        httpsUsername: String?,
        httpsToken: String?,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        let duplicatedArgs: [UnsafeMutablePointer<CChar>] = argv.compactMap { strdup($0) }
        defer {
            for ptr in duplicatedArgs {
                free(ptr)
            }
        }

        let constArgs: [UnsafePointer<CChar>] = duplicatedArgs.map { UnsafePointer($0) }
        let result: VibeArborGitResult = withOptionalCString(sshPrivateKeyPEM) { sshPrivPtr in
            withOptionalCString(sshPublicKey) { sshPubPtr in
                withOptionalCString(httpsUsername) { httpsUserPtr in
                    withOptionalCString(httpsToken) { httpsTokenPtr in
                        cwd.withCString { cwdPtr in
                            if constArgs.isEmpty {
                                return "".withCString { emptyCString in
                                    var dummyArg = emptyCString
                                    return withUnsafePointer(to: &dummyArg) { argvPtr in
                                        vibearbor_git_cli_exec(
                                            0,
                                            argvPtr,
                                            cwdPtr,
                                            sshPrivPtr,
                                            sshPubPtr,
                                            httpsUserPtr,
                                            httpsTokenPtr
                                        )
                                    }
                                }
                            }
                            return constArgs.withUnsafeBufferPointer { buffer in
                                // Safe: `constArgs` is non-empty, so `buffer.baseAddress` is guaranteed non-nil.
                                vibearbor_git_cli_exec(
                                    Int32(constArgs.count),
                                    buffer.baseAddress!,
                                    cwdPtr,
                                    sshPrivPtr,
                                    sshPubPtr,
                                    httpsUserPtr,
                                    httpsTokenPtr
                                )
                            }
                        }
                    }
                }
            }
        }
        Self.replyAndFree(result, reply: reply)
    }

    func statusJSON(repoPath: String, reply: @escaping @Sendable (Int32, String, String) -> Void) {
        let result = repoPath.withCString { pathPtr in
            vibearbor_git_status_json(pathPtr)
        }
        Self.replyAndFree(result, reply: reply)
    }

    func diffJSON(
        repoPath: String,
        filePath: String?,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        let result = repoPath.withCString { pathPtr in
            withOptionalCString(filePath) { filePtr in
                vibearbor_git_diff_json(pathPtr, filePtr)
            }
        }
        Self.replyAndFree(result, reply: reply)
    }

    func worktreeListJSON(repoPath: String, reply: @escaping @Sendable (Int32, String, String) -> Void) {
        let result = repoPath.withCString { pathPtr in
            vibearbor_git_worktree_list_json(pathPtr)
        }
        Self.replyAndFree(result, reply: reply)
    }

    private static func replyAndFree(
        _ result: VibeArborGitResult,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        defer {
            vibearbor_git_result_free(result)
        }
        let stdout = result.stdout_utf8.map { String(cString: $0) } ?? ""
        let stderr = result.stderr_utf8.map { String(cString: $0) } ?? ""
        reply(result.exit_code, stdout, stderr)
    }
}

private func withOptionalCString<R>(
    _ value: String?,
    _ body: (UnsafePointer<CChar>?) -> R
) -> R {
    if let value {
        return value.withCString { ptr in
            body(ptr)
        }
    }
    return body(nil)
}
