import Darwin
import ExtensionFoundation
import Foundation
import os
import VibeArborContracts
import VibeArborCore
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

/// Out-of-process XPC service bridging `VABunWorkerXPCProtocol` calls to `VibeArborJSRuntime` and `VibeArborRuntimeFFI`.
final class BunWorkerXPCService: NSObject, BunWorkerXPCProtocol, @unchecked Sendable {
    private let serverLock = NSLock()
    private let jsRuntime = VibeArborJSRuntime()

    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void) {
        let version = VibeArborJSRuntime.runtimeVersion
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
        let result = jsRuntime.execute(argv: argv, cwd: cwd, env: env)
        reply(result.exitCode, result.stdout, result.stderr)
    }

#if DEBUG
    func triggerIntentionalExit(code: Int32) {
        Darwin.exit(code)
    }
#endif
}
