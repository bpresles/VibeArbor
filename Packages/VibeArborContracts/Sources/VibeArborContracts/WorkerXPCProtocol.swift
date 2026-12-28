import Foundation

/// XPC interface exported by `BunRuntimeWorker` and consumed by the host `ProcessBroker`.
@objc(VABunWorkerXPCProtocol)
public protocol BunWorkerXPCProtocol {
    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void)
    func startLoopbackServer(port: UInt16, rootPath: String, allowLAN: Bool, reply: @escaping @Sendable (Bool, UInt16, String?) -> Void)
    func stopLoopbackServer(reply: @escaping @Sendable () -> Void)
    func runCommand(argv: [String], cwd: String, env: [String: String], reply: @escaping @Sendable (Int32, String, String) -> Void)
#if DEBUG
    func triggerIntentionalExit(code: Int32)
#endif
}

/// Builds a configured `NSXPCInterface` for `BunWorkerXPCProtocol` with explicit collection class whitelisting.
public func makeBunWorkerXPCInterface() -> NSXPCInterface {
    let interface = NSXPCInterface(with: BunWorkerXPCProtocol.self)
    let runSelector = #selector(BunWorkerXPCProtocol.runCommand(argv:cwd:env:reply:))

    if let argvClasses = NSSet(array: [NSArray.self, NSString.self]) as? Set<AnyHashable> {
        interface.setClasses(argvClasses, for: runSelector, argumentIndex: 0, ofReply: false)
    }
    if let envClasses = NSSet(array: [NSDictionary.self, NSString.self]) as? Set<AnyHashable> {
        interface.setClasses(envClasses, for: runSelector, argumentIndex: 2, ofReply: false)
    }

    return interface
}
