import Foundation

/// XPC interface exported by `BunRuntimeWorker` and consumed by the host `ProcessBroker`.
@objc(VABunWorkerXPCProtocol)
public protocol BunWorkerXPCProtocol {
    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void)
    func startLoopbackServer(port: UInt16, rootPath: String, allowLAN: Bool, reply: @escaping @Sendable (Bool, UInt16, String?) -> Void)
    func stopLoopbackServer(reply: @escaping @Sendable () -> Void)
    func runCommand(argv: [String], cwd: String, env: [String: String], reply: @escaping @Sendable (Int32, String, String) -> Void)
    func runCommandWithID(
        commandID: String,
        argv: [String],
        cwd: String,
        env: [String: String],
        reply: @escaping @Sendable (Int32, String, String) -> Void
    )
    func cancelCommand(commandID: String)
    func startDevServer(configJSON: Data, reply: @escaping @Sendable (Data) -> Void)
    func getDevServerStatus(reply: @escaping @Sendable (Data) -> Void)
    func notifyFilesChanged(paths: [String], reply: @escaping @Sendable (Int32) -> Void)
    func setDevServerWatcherPaused(_ paused: Bool)
#if DEBUG
    func triggerIntentionalExit(code: Int32)
#endif
}

/// Client callback XPC interface exported by `BunWorkerHost` for streaming command output and dev server updates.
@objc(VABunWorkerClientXPCProtocol)
public protocol BunWorkerClientXPCProtocol {
    func didEmitOutput(commandID: String, stream: String, chunk: String)
    func didUpdateDevServer(statusJSON: Data)
}

/// Builds a configured `NSXPCInterface` for `BunWorkerXPCProtocol` with explicit collection class whitelisting.
public func makeBunWorkerXPCInterface() -> NSXPCInterface {
    let interface = NSXPCInterface(with: BunWorkerXPCProtocol.self)
    let runSelector = #selector(BunWorkerXPCProtocol.runCommand(argv:cwd:env:reply:))
    let runWithIDSelector = #selector(BunWorkerXPCProtocol.runCommandWithID(commandID:argv:cwd:env:reply:))
    let notifySelector = #selector(BunWorkerXPCProtocol.notifyFilesChanged(paths:reply:))

    if let argvClasses = NSSet(array: [NSArray.self, NSString.self]) as? Set<AnyHashable> {
        interface.setClasses(argvClasses, for: runSelector, argumentIndex: 0, ofReply: false)
        interface.setClasses(argvClasses, for: runWithIDSelector, argumentIndex: 1, ofReply: false)
        interface.setClasses(argvClasses, for: notifySelector, argumentIndex: 0, ofReply: false)
    }
    if let envClasses = NSSet(array: [NSDictionary.self, NSString.self]) as? Set<AnyHashable> {
        interface.setClasses(envClasses, for: runSelector, argumentIndex: 2, ofReply: false)
        interface.setClasses(envClasses, for: runWithIDSelector, argumentIndex: 3, ofReply: false)
    }

    return interface
}

/// Builds a configured `NSXPCInterface` for `BunWorkerClientXPCProtocol`.
public func makeBunWorkerClientXPCInterface() -> NSXPCInterface {
    NSXPCInterface(with: BunWorkerClientXPCProtocol.self)
}
