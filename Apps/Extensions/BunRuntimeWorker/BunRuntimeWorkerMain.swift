import Darwin
import ExtensionFoundation
import Foundation
import os
import VibeArborContracts
import VibeArborRuntimeFFI

@main
struct BunRuntimeWorkerExtension: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "app.vibearbor.ios", name: "bun-worker")
    }

    private let service = BunWorkerXPCService()

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { [service] connection in
            connection.exportedInterface = makeBunWorkerXPCInterface()
            connection.exportedObject = service
            connection.resume()
            return true
        }
    }
}

/// Out-of-process XPC service bridging `VABunWorkerXPCProtocol` calls to `VibeArborRuntimeFFI`.
final class BunWorkerXPCService: NSObject, BunWorkerXPCProtocol, @unchecked Sendable {
    private let serverLock = NSLock()

    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void) {
        let version = String(cString: vibearbor_runtime_version())
        let availableMemory = UInt64(os_proc_available_memory())
        let pid = getpid()
        reply(version, availableMemory, pid)
    }

    func startLoopbackServer(
        port: UInt16,
        rootPath: String,
        allowLAN: Bool,
        reply: @escaping @Sendable (Bool, UInt16, String?) -> Void
    ) {
        serverLock.lock()
        var boundPort: UInt16 = 0
        let status: Int32 = rootPath.withCString { rootPtr in
            vibearbor_runtime_start_http_server(
                port,
                rootPtr,
                allowLAN ? 1 : 0,
                &boundPort
            )
        }
        serverLock.unlock()

        if status == 0 {
            reply(true, boundPort, nil)
        } else {
            reply(false, boundPort, "vibearbor_runtime_start_http_server failed with code \(status)")
        }
    }

    func stopLoopbackServer(reply: @escaping @Sendable () -> Void) {
        serverLock.lock()
        vibearbor_runtime_stop_http_server()
        serverLock.unlock()
        reply()
    }

    func runCommand(
        argv: [String],
        cwd: String,
        env: [String: String],
        reply: @escaping @Sendable (Int32, String, String) -> Void
    ) {
        _ = env // Reserved for upcoming M1 environment injection.

        let duplicatedArgs: [UnsafeMutablePointer<CChar>] = argv.compactMap { strdup($0) }
        defer {
            for ptr in duplicatedArgs {
                free(ptr)
            }
        }

        let constArgs: [UnsafePointer<CChar>] = duplicatedArgs.map { UnsafePointer($0) }
        let result: VibeArborCommandResult = if constArgs.isEmpty {
            "".withCString { emptyCString in
                var dummyArg = emptyCString
                return cwd.withCString { cwdPtr in
                    withUnsafePointer(to: &dummyArg) { argvPtr in
                        vibearbor_runtime_exec(0, argvPtr, cwdPtr)
                    }
                }
            }
        } else {
            constArgs.withUnsafeBufferPointer { buffer in
                cwd.withCString { cwdPtr in
                    // Safe: `constArgs` is non-empty, so `buffer.baseAddress` is guaranteed non-nil.
                    vibearbor_runtime_exec(Int32(constArgs.count), buffer.baseAddress!, cwdPtr)
                }
            }
        }
        defer {
            vibearbor_command_result_free(result)
        }

        let stdout = result.stdout_utf8.map { String(cString: $0) } ?? ""
        let stderr = result.stderr_utf8.map { String(cString: $0) } ?? ""
        reply(result.exit_code, stdout, stderr)
    }

#if DEBUG
    func triggerIntentionalExit(code: Int32) {
        Darwin.exit(code)
    }
#endif
}
