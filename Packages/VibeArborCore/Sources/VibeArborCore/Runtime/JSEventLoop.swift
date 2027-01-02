import Darwin
import Foundation
import JavaScriptCore
import Security

/// Outcome of draining the cooperative `JSEventLoop`.
enum JSEventLoopDrainOutcome: Sendable, Equatable {
    case idle
    case exited(Int32)
    case timedOut
    case cancelled
}

/// Thread-safe atomic cancellation flag shared across `JSEventLoop` and async tasks.
final class JSCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
        }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

/// Single-threaded cooperative event loop executing all `JSContext` work on one dedicated worker thread.
final class JSEventLoop: @unchecked Sendable {
    private struct TimerEntry {
        let id: Int
        var fireTimeNs: UInt64
        let intervalNs: UInt64?
        let callback: JSValue
        let args: [JSValue]
        var isRef: Bool
    }

    private struct ImmediateEntry {
        let id: Int
        let callback: JSValue
        let args: [JSValue]
    }

    private struct FetchEntry {
        let id: Int
        let resolve: JSValue
        let reject: JSValue
        let requestURL: String
        var task: URLSessionDataTask?
        var redirectDelegate: FetchRedirectDelegate?
        var settled: Bool
    }

    private final class WorkerThread: Thread {
        private let condition = NSCondition()
        private var queue: [() -> Void] = []
        private var stopped = false
        private var loopExited = false

        override func main() {
            while true {
                var batch: [() -> Void] = []
                condition.lock()
                while queue.isEmpty && !stopped {
                    condition.wait()
                }
                if stopped && queue.isEmpty {
                    loopExited = true
                    condition.broadcast()
                    condition.unlock()
                    return
                }
                batch = queue
                queue.removeAll(keepingCapacity: true)
                condition.unlock()

                for task in batch {
                    autoreleasepool {
                        task()
                    }
                }
            }
        }

        @discardableResult
        func enqueue(_ work: @escaping () -> Void) -> Bool {
            condition.lock()
            guard !stopped else {
                condition.unlock()
                return false
            }
            queue.append(work)
            condition.signal()
            condition.unlock()
            return true
        }

        func performSync<T>(_ work: @escaping () -> T) -> T? {
            if Thread.current === self {
                return autoreleasepool {
                    work()
                }
            }
            var result: T?
            let done = NSCondition()
            var isDone = false

            let enqueued = enqueue {
                let outcome = work()
                done.lock()
                result = outcome
                isDone = true
                done.signal()
                done.unlock()
            }
            guard enqueued else {
                return nil
            }

            done.lock()
            while !isDone {
                done.wait()
            }
            done.unlock()

            return result
        }

        func stopAndWait() {
            condition.lock()
            stopped = true
            condition.broadcast()
            while !loopExited && isExecuting {
                condition.wait(until: Date().addingTimeInterval(0.05))
            }
            condition.unlock()
        }
    }

    private let workerThread: WorkerThread
    private let wakeupCondition = NSCondition()
    private var wakeupPending = false

    private weak var context: JSContext?
    private weak var session: JSSession?
    private let urlSession: URLSession
    private let cancelFlag: JSCancelFlag
    private let startTimeNs: UInt64

    // Only accessed on `workerThread`
    private var timers: [Int: TimerEntry] = [:]
    private var immediates: [ImmediateEntry] = []
    private var fetches: [Int: FetchEntry] = [:]
    private var nextTimerID = 1
    private var nextFetchID = 1
    private var pendingAsyncCount = 0
    private var activeServeCount = 0
    private var stopped = false
    private var traceRejections = false

    init(urlSession: URLSession, cancelFlag: JSCancelFlag = JSCancelFlag()) {
        self.urlSession = urlSession
        self.cancelFlag = cancelFlag
        self.startTimeNs = Self.monotonicNowNs()
        self.workerThread = WorkerThread()
        self.workerThread.name = "app.vibearbor.js-event-loop"
        self.workerThread.qualityOfService = .userInitiated
        self.workerThread.start()
    }

    deinit {
        stop()
    }

    func stop() {
        let alreadyStopped: Bool = wakeupCondition.withLock {
            if stopped { return true }
            stopped = true
            return false
        }
        guard !alreadyStopped else { return }

        workerThread.performSync {
            for (_, entry) in self.fetches {
                entry.task?.cancel()
            }
            self.fetches.removeAll()
            self.timers.removeAll()
            self.immediates.removeAll()
            self.pendingAsyncCount = 0
            self.activeServeCount = 0
            self.context = nil
            self.session = nil
        }
        workerThread.stopAndWait()
        signalWakeup()
    }

    @discardableResult
    func performSync<T>(_ body: @escaping () -> T) -> T? {
        workerThread.performSync(body)
    }

    @discardableResult
    func enqueueAsync(_ body: @escaping @Sendable () -> Void) -> Bool {
        let enqueued = workerThread.enqueue {
            body()
        }
        if enqueued {
            signalWakeup()
        }
        return enqueued
    }

    func incrementPendingAsync() {
        performSync {
            self.pendingAsyncCount += 1
        }
        signalWakeup()
    }

    func decrementPendingAsync() {
        performSync {
            self.pendingAsyncCount = max(0, self.pendingAsyncCount - 1)
        }
        signalWakeup()
    }

    /// Updates the active `Bun.serve` count (must be called on or dispatched to the worker thread).
    func setActiveServeCountOnWorkerThread(_ count: Int) {
        activeServeCount = max(0, count)
        signalWakeup()
    }

    func signalWakeup() {
        wakeupCondition.lock()
        wakeupPending = true
        wakeupCondition.broadcast()
        wakeupCondition.unlock()
    }

    func installGlobals(on context: JSContext, session: JSSession) {
        performSync {
            self.context = context
            self.session = session

            let traceRejections = session.env["VIBEARBOR_TRACE_REJECTIONS"] == "1"
            self.traceRejections = traceRejections
            context.setObject(traceRejections, forKeyedSubscript: "__vaTraceRejectionsEnabled" as NSString)

            self.installTimerBindings(on: context)
            self.installPlatformHelpers(on: context)
            self.installFetchBindings(on: context)
            _ = context.evaluateScript(Self.webGlobalsJS)
        }
    }

    /// Installs web/timer/microtask globals on a standalone `JSContext` without requiring a `JSSession`.
    /// Must be called on or via `performSync` on the event loop's worker thread.
    func installStandaloneGlobals(on context: JSContext) {
        performSync {
            self.context = context
            self.session = nil
            self.traceRejections = false
            context.setObject(false, forKeyedSubscript: "__vaTraceRejectionsEnabled" as NSString)

            let noopLog: @convention(block) (String) -> Void = { _ in }
            if context.objectForKeyedSubscript("__vaStdout")?.isUndefined ?? true {
                context.setObject(noopLog, forKeyedSubscript: "__vaStdout" as NSString)
            }
            if context.objectForKeyedSubscript("__vaStderr")?.isUndefined ?? true {
                context.setObject(noopLog, forKeyedSubscript: "__vaStderr" as NSString)
            }

            self.installTimerBindings(on: context)
            self.installPlatformHelpers(on: context)
            self.installFetchBindings(on: context)
            _ = context.evaluateScript(Self.webGlobalsJS)
        }
    }

    /// Switches the active `JSContext` driven by `drainUntilIdle` (must be called on the worker thread).
    func setActiveContext(_ context: JSContext?) {
        self.context = context
    }

    private func flushUnhandledRejectionsOnWorkerThread() {
        guard traceRejections, let ctx = self.context else { return }
        _ = ctx.evaluateScript("if (typeof __vaFlushUnhandledRejections === 'function') __vaFlushUnhandledRejections();")
    }

    func drainMicrotasks() {
        performSync {
            guard let ctx = self.context else { return }
            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            self.flushUnhandledRejectionsOnWorkerThread()
        }
    }

    func drainUntilIdle(
        timeout: TimeInterval,
        cancelCheck: (@Sendable () -> Bool)? = nil,
        until stopCondition: (@Sendable () -> Bool)? = nil
    ) -> JSEventLoopDrainOutcome {
        let isInfinite = !timeout.isFinite
        let deadlineNs: UInt64 = isInfinite
            ? UInt64.max
            : (Self.monotonicNowNs() &+ UInt64(max(0.01, timeout) * 1_000_000_000))

        while true {
            if cancelFlag.isCancelled || (cancelCheck?() == true) {
                return .cancelled
            }
            if stopCondition?() == true {
                performSync {
                    self.flushUnhandledRejectionsOnWorkerThread()
                }
                return .idle
            }

            enum TickResult {
                case idle
                case exited(Int32)
                case wait(untilNs: UInt64)
            }

            let tickResult: TickResult = performSync {
                guard let ctx = self.context else {
                    return .idle
                }

                if let code = self.session?.exitCode {
                    self.flushUnhandledRejectionsOnWorkerThread()
                    return .exited(code)
                }
                if stopCondition?() == true {
                    self.flushUnhandledRejectionsOnWorkerThread()
                    return .idle
                }

                // 1. Drain microtasks
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                self.flushUnhandledRejectionsOnWorkerThread()
                if let code = self.session?.exitCode {
                    return .exited(code)
                }
                if stopCondition?() == true {
                    return .idle
                }

                // 2. Drain currently queued immediates
                if !self.immediates.isEmpty {
                    let batch = self.immediates
                    self.immediates.removeAll(keepingCapacity: true)
                    for imm in batch {
                        if self.cancelFlag.isCancelled || (cancelCheck?() == true) || (stopCondition?() == true) {
                            break
                        }
                        _ = imm.callback.call(withArguments: imm.args)
                        _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                        self.flushUnhandledRejectionsOnWorkerThread()
                        if let code = self.session?.exitCode {
                            return .exited(code)
                        }
                    }
                    if stopCondition?() == true {
                        return .idle
                    }
                }

                // 3. Fire due timers (sorted by fireTimeNs, then id)
                let now = Self.monotonicNowNs()
                let dueTimers = self.timers.values
                    .filter { $0.fireTimeNs <= now }
                    .sorted {
                        if $0.fireTimeNs != $1.fireTimeNs {
                            return $0.fireTimeNs < $1.fireTimeNs
                        }
                        return $0.id < $1.id
                    }

                for timer in dueTimers {
                    // May have been cleared by a previous callback in this tick
                    guard self.timers[timer.id] != nil else { continue }
                    if self.cancelFlag.isCancelled || (cancelCheck?() == true) || (stopCondition?() == true) {
                        break
                    }

                    if let intervalNs = timer.intervalNs {
                        var nextFire = timer.fireTimeNs &+ intervalNs
                        let currentNow = Self.monotonicNowNs()
                        if nextFire <= currentNow {
                            nextFire = currentNow &+ intervalNs
                        }
                        self.timers[timer.id]?.fireTimeNs = nextFire
                    } else {
                        self.timers.removeValue(forKey: timer.id)
                    }

                    _ = timer.callback.call(withArguments: timer.args)
                    _ = ctx.evaluateScript("__vaDrainMicrotasks();")
                    self.flushUnhandledRejectionsOnWorkerThread()
                    if let code = self.session?.exitCode {
                        return .exited(code)
                    }
                }

                if stopCondition?() == true {
                    return .idle
                }

                // Check if any microtasks or immediates or pending async ops or ref'd timers remain
                let hasImmediates = !self.immediates.isEmpty
                let hasMicrotasks = ctx.evaluateScript("(__vaMicrotasks && __vaMicrotasks.length > 0)")?.toBool() ?? false
                if hasImmediates || hasMicrotasks {
                    return .wait(untilNs: Self.monotonicNowNs())
                }

                let hasRefTimers = self.timers.values.contains(where: { $0.isRef })
                if !hasRefTimers && self.pendingAsyncCount == 0 && self.activeServeCount == 0 {
                    self.flushUnhandledRejectionsOnWorkerThread()
                    return .idle
                }

                let nextTimerNs = self.timers.values
                    .filter { $0.isRef || self.pendingAsyncCount > 0 || self.activeServeCount > 0 }
                    .map(\.fireTimeNs)
                    .min()
                let nextWake = min(nextTimerNs ?? deadlineNs, deadlineNs)
                return .wait(untilNs: nextWake)
            } ?? .idle

            switch tickResult {
            case .idle:
                return .idle
            case let .exited(code):
                return .exited(code)
            case let .wait(untilNs):
                if cancelFlag.isCancelled || (cancelCheck?() == true) {
                    return .cancelled
                }
                let now = Self.monotonicNowNs()
                if !isInfinite && now >= deadlineNs {
                    performSync {
                        self.flushUnhandledRejectionsOnWorkerThread()
                    }
                    return .timedOut
                }
                let targetNs = min(untilNs, deadlineNs)
                if targetNs <= now {
                    continue
                }
                let waitSeconds = min(Double(targetNs - now) / 1_000_000_000.0, 0.05)
                wakeupCondition.lock()
                if !wakeupPending {
                    wakeupCondition.wait(until: Date().addingTimeInterval(waitSeconds))
                }
                wakeupPending = false
                wakeupCondition.unlock()
            }
        }
    }

    // MARK: - Bindings Installation

    private func installTimerBindings(on context: JSContext) {
        let scheduleTimer: @convention(block) (JSValue, Double, JSValue, Bool) -> Int = { [weak self] callback, delayMs, argsVal, isInterval in
            guard let self else { return -1 }
            guard callback.isObject else { return -1 }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let clampedMs = max(0, delayMs.isFinite ? delayMs : 0)
            let delayNs = UInt64(clampedMs * 1_000_000)
            let now = Self.monotonicNowNs()
            let args = Self.extractArrayElements(argsVal)
            self.timers[id] = TimerEntry(
                id: id,
                fireTimeNs: now &+ delayNs,
                intervalNs: isInterval ? max(1_000_000, delayNs) : nil,
                callback: callback,
                args: args,
                isRef: true
            )
            self.signalWakeup()
            return id
        }

        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)
        }

        let setTimerRef: @convention(block) (Int, Bool) -> Void = { [weak self] id, isRef in
            self?.timers[id]?.isRef = isRef
        }

        let scheduleImmediate: @convention(block) (JSValue, JSValue) -> Int = { [weak self] callback, argsVal in
            guard let self else { return -1 }
            guard callback.isObject else { return -1 }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let args = Self.extractArrayElements(argsVal)
            self.immediates.append(ImmediateEntry(id: id, callback: callback, args: args))
            self.signalWakeup()
            return id
        }

        let clearImmediate: @convention(block) (Int) -> Void = { [weak self] id in
            self?.immediates.removeAll { $0.id == id }
        }

        context.setObject(scheduleTimer, forKeyedSubscript: "__vaScheduleTimer" as NSString)
        context.setObject(clearTimer, forKeyedSubscript: "__vaClearTimer" as NSString)
        context.setObject(setTimerRef, forKeyedSubscript: "__vaSetTimerRef" as NSString)
        context.setObject(scheduleImmediate, forKeyedSubscript: "__vaScheduleImmediate" as NSString)
        context.setObject(clearImmediate, forKeyedSubscript: "__vaClearImmediate" as NSString)
    }

    private func installPlatformHelpers(on context: JSContext) {
        let perfNow: @convention(block) () -> Double = { [weak self] in
            guard let self else { return 0 }
            let elapsed = Self.monotonicNowNs() &- self.startTimeNs
            return Double(elapsed) / 1_000_000.0
        }

        let nanosecondsNow: @convention(block) () -> Double = { [weak self] in
            guard let self else { return 0 }
            return Double(Self.monotonicNowNs() &- self.startTimeNs)
        }

        let randomUUID: @convention(block) () -> String = {
            UUID().uuidString.lowercased()
        }

        let getRandomValues: @convention(block) (JSValue) -> JSValue = { [weak self, weak context] typedArrayVal in
            guard let ctx = context else { return typedArrayVal }
            guard let ptrAndLen = Self.typedArrayMutableBytes(value: typedArrayVal, in: ctx, wasmBridge: self?.session?.wasmBridge) else {
                ctx.exception = JSValue(newErrorFromMessage: "TypeError: Failed to execute 'getRandomValues' on 'Crypto': parameter 1 is not of type 'ArrayBufferView'.", in: ctx)
                return typedArrayVal
            }
            if ptrAndLen.byteLength > 65_536 {
                ctx.exception = JSValue(newErrorFromMessage: "QuotaExceededError: The ArrayBufferView's byte length (\(ptrAndLen.byteLength)) exceeds the number of bytes of entropy available via this API (65536).", in: ctx)
                return typedArrayVal
            }
            if ptrAndLen.byteLength > 0, let ptr = ptrAndLen.pointer {
                let status = SecRandomCopyBytes(kSecRandomDefault, ptrAndLen.byteLength, ptr)
                if status != errSecSuccess {
                    ctx.exception = JSValue(newErrorFromMessage: "CryptoError: SecRandomCopyBytes failed (\(status))", in: ctx)
                }
            }
            return typedArrayVal
        }

        let utf8Encode: @convention(block) (String) -> JSValue = { [weak context] str in
            guard let ctx = context else { return JSValue() }
            let data = Data(str.utf8)
            return Self.makeUint8Array(from: data, in: ctx)
        }

        let utf8Decode: @convention(block) (JSValue) -> String = { [weak self, weak context] val in
            guard let ctx = context else { return "" }
            guard let data = Self.extractBytes(from: val, in: ctx, wasmBridge: self?.session?.wasmBridge) else {
                return ""
            }
            return String(decoding: data, as: UTF8.self)
        }

        let base64Encode: @convention(block) (String) -> String = { [weak context] str in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(str.utf16.count)
            for scalar in str.unicodeScalars {
                if scalar.value > 0xFF {
                    if let ctx = context {
                        ctx.exception = JSValue(newErrorFromMessage: "InvalidCharacterError: String contains characters outside the Latin1 range.", in: ctx)
                    }
                    return ""
                }
                bytes.append(UInt8(scalar.value))
            }
            return Data(bytes).base64EncodedString()
        }

        let base64Decode: @convention(block) (String) -> String = { [weak context] encoded in
            let cleaned = encoded.filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: cleaned) else {
                if let ctx = context {
                    ctx.exception = JSValue(newErrorFromMessage: "InvalidCharacterError: The string to be decoded is not correctly encoded.", in: ctx)
                }
                return ""
            }
            return String(data.map { Character(UnicodeScalar($0)) })
        }

        let parseURLComponents: @convention(block) (String, JSValue) -> Any = { raw, baseVal in
            let baseURL: URL?
            if let baseStr = baseVal.isString ? baseVal.toString() : nil, !baseStr.isEmpty {
                baseURL = URL(string: baseStr)
            } else {
                baseURL = nil
            }
            guard let parsed = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  let scheme = parsed.scheme, !scheme.isEmpty
            else {
                return NSNull()
            }
            let comps = URLComponents(url: parsed, resolvingAgainstBaseURL: true)
            let proto = scheme.lowercased() + ":"
            let username = comps?.user ?? ""
            let password = comps?.password ?? ""
            let hostname = comps?.host?.lowercased() ?? ""
            let port = comps?.port.map(String.init) ?? ""
            let host = port.isEmpty ? hostname : "\(hostname):\(port)"
            let pathname = comps?.percentEncodedPath.isEmpty == false ? (comps?.percentEncodedPath ?? "/") : (proto == "http:" || proto == "https:" || proto == "file:" ? "/" : "")
            let search = comps?.percentEncodedQuery.map { $0.isEmpty ? "" : "?\($0)" } ?? ""
            let hash = comps?.percentEncodedFragment.map { $0.isEmpty ? "" : "#\($0)" } ?? ""
            let origin: String
            if proto == "http:" || proto == "https:" {
                origin = "\(proto)//\(host)"
            } else {
                origin = "null"
            }
            return [
                "href": parsed.absoluteString,
                "protocol": proto,
                "username": username,
                "password": password,
                "hostname": hostname,
                "port": port,
                "host": host,
                "origin": origin,
                "pathname": pathname,
                "search": search,
                "hash": hash,
            ]
        }

        context.setObject(perfNow, forKeyedSubscript: "__vaPerfNow" as NSString)
        context.setObject(nanosecondsNow, forKeyedSubscript: "__vaNanoseconds" as NSString)
        context.setObject(randomUUID, forKeyedSubscript: "__vaRandomUUID" as NSString)
        context.setObject(getRandomValues, forKeyedSubscript: "__vaGetRandomValues" as NSString)
        context.setObject(utf8Encode, forKeyedSubscript: "__vaUTF8Encode" as NSString)
        context.setObject(utf8Decode, forKeyedSubscript: "__vaUTF8Decode" as NSString)
        context.setObject(base64Encode, forKeyedSubscript: "__vaBase64Encode" as NSString)
        context.setObject(base64Decode, forKeyedSubscript: "__vaBase64Decode" as NSString)
        context.setObject(parseURLComponents, forKeyedSubscript: "__vaParseURL" as NSString)
    }

    private func installFetchBindings(on context: JSContext) {
        let startFetch: @convention(block) (String, String, JSValue, JSValue, String, JSValue, JSValue) -> Int = {
            [weak self] urlStr, method, headersVal, bodyVal, redirectMode, resolveFn, rejectFn in
            guard let self, let ctx = self.context else { return -1 }

            guard let url = URL(string: urlStr) else {
                _ = rejectFn.call(withArguments: [JSValue(newErrorFromMessage: "TypeError: Invalid URL: \(urlStr)", in: ctx) as Any])
                return -1
            }

            if let validationError = Self.validateFetchURL(url) {
                _ = rejectFn.call(withArguments: [JSValue(newErrorFromMessage: validationError, in: ctx) as Any])
                return -1
            }

            var request = URLRequest(url: url)
            request.httpMethod = method.isEmpty ? "GET" : method.uppercased()

            if let headerPairs = headersVal.toArray() as? [[String]] {
                for pair in headerPairs where pair.count >= 2 {
                    request.addValue(pair[1], forHTTPHeaderField: pair[0])
                }
            }

            if bodyVal.isString {
                request.httpBody = Data((bodyVal.toString() ?? "").utf8)
            } else if !bodyVal.isNull && !bodyVal.isUndefined {
                if let bodyData = Self.extractBytes(from: bodyVal, in: ctx, wasmBridge: self.session?.wasmBridge) {
                    request.httpBody = bodyData
                }
            }

            let fetchID = self.nextFetchID
            self.nextFetchID += 1
            self.pendingAsyncCount += 1

            let redirectDelegate = FetchRedirectDelegate(mode: redirectMode)
            self.fetches[fetchID] = FetchEntry(
                id: fetchID,
                resolve: resolveFn,
                reject: rejectFn,
                requestURL: url.absoluteString,
                task: nil,
                redirectDelegate: redirectDelegate,
                settled: false
            )

            let task = self.urlSession.dataTask(with: request) { [weak self] data, response, error in
                guard let self else { return }
                self.enqueueAsync {
                    self.completeFetch(
                        fetchID: fetchID,
                        data: data,
                        response: response,
                        error: error
                    )
                }
            }
            task.delegate = redirectDelegate
            self.fetches[fetchID]?.task = task
            task.resume()
            self.signalWakeup()
            return fetchID
        }

        let abortFetch: @convention(block) (Int, String) -> Void = { [weak self] fetchID, reason in
            guard let self else { return }
            guard var entry = self.fetches[fetchID], !entry.settled else { return }
            entry.settled = true
            self.fetches[fetchID] = entry
            entry.task?.cancel()
            self.pendingAsyncCount = max(0, self.pendingAsyncCount - 1)
            if let ctx = self.context {
                let err = ctx.evaluateScript("new DOMException(\(Self.jsonStringLiteral(reason) ?? "\"Aborted\""), 'AbortError')")
                    ?? JSValue(newErrorFromMessage: reason, in: ctx)
                _ = entry.reject.call(withArguments: [err as Any])
                _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            }
            self.fetches.removeValue(forKey: fetchID)
            self.signalWakeup()
        }

        context.setObject(startFetch, forKeyedSubscript: "__vaStartFetch" as NSString)
        context.setObject(abortFetch, forKeyedSubscript: "__vaAbortFetch" as NSString)
    }

    private func completeFetch(
        fetchID: Int,
        data: Data?,
        response: URLResponse?,
        error: Error?
    ) {
        guard var entry = fetches[fetchID], !entry.settled else { return }
        entry.settled = true
        fetches.removeValue(forKey: fetchID)
        pendingAsyncCount = max(0, pendingAsyncCount - 1)

        guard let ctx = context else { return }

        if let redirectErr = entry.redirectDelegate?.rejectedError {
            let err = JSValue(newErrorFromMessage: "TypeError: \(redirectErr)", in: ctx)
            _ = entry.reject.call(withArguments: [err as Any])
            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            return
        }

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                let err = ctx.evaluateScript("new DOMException('The operation was aborted.', 'AbortError')")
                    ?? JSValue(newErrorFromMessage: "AbortError", in: ctx)
                _ = entry.reject.call(withArguments: [err as Any])
            } else {
                let err = JSValue(newErrorFromMessage: "TypeError: fetch failed: \(error.localizedDescription)", in: ctx)
                _ = entry.reject.call(withArguments: [err as Any])
            }
            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            return
        }

        guard let httpResp = response as? HTTPURLResponse else {
            let err = JSValue(newErrorFromMessage: "TypeError: fetch did not receive an HTTP response", in: ctx)
            _ = entry.reject.call(withArguments: [err as Any])
            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            return
        }

        if let finalURL = httpResp.url, let validationErr = Self.validateFetchURL(finalURL) {
            let err = JSValue(newErrorFromMessage: "TypeError: \(validationErr)", in: ctx)
            _ = entry.reject.call(withArguments: [err as Any])
            _ = ctx.evaluateScript("__vaDrainMicrotasks();")
            return
        }

        let bodyData = data ?? Data()
        let bytesVal = Self.makeUint8Array(from: bodyData, in: ctx)
        var headerPairs: [[String]] = []
        for (k, v) in httpResp.allHeaderFields {
            headerPairs.append([String(describing: k), String(describing: v)])
        }

        let statusText = HTTPURLResponse.localizedString(forStatusCode: httpResp.statusCode)
        let finalURLStr = httpResp.url?.absoluteString ?? entry.requestURL
        let redirected = (entry.redirectDelegate?.didRedirect ?? false)

        if let makeResp = ctx.objectForKeyedSubscript("__vaMakeFetchResponse") {
            let respObj = makeResp.call(withArguments: [
                httpResp.statusCode,
                statusText,
                headerPairs,
                bytesVal,
                finalURLStr,
                redirected,
            ])
            _ = entry.resolve.call(withArguments: [respObj as Any])
        }
        _ = ctx.evaluateScript("__vaDrainMicrotasks();")
    }

    // MARK: - TypedArray & URL Helpers

    static func makeUint8Array(from data: Data, in context: JSContext) -> JSValue {
        let ctxRef = context.jsGlobalContextRef
        var exc: JSValueRef?
        let obj = JSObjectMakeTypedArray(ctxRef, kJSTypedArrayTypeUint8Array, data.count, &exc)
        guard let obj, exc == nil else {
            return context.evaluateScript("new Uint8Array(0)") ?? JSValue(undefinedIn: context)
        }
        if !data.isEmpty, let dest = JSObjectGetTypedArrayBytesPtr(ctxRef, obj, &exc), exc == nil {
            data.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(dest, src, data.count)
                }
            }
        }
        return JSValue(jsValueRef: obj, in: context)
    }

    static func extractBytes(from value: JSValue, in context: JSContext, wasmBridge: WebAssemblyBridge? = nil) -> Data? {
        guard !value.isNull && !value.isUndefined else { return nil }
        let ctxRef = context.jsGlobalContextRef
        guard let objRef = JSValueToObject(ctxRef, value.jsValueRef, nil) else { return nil }

        var exc: JSValueRef?
        let type = JSValueGetTypedArrayType(ctxRef, objRef, &exc)
        guard exc == nil else { return nil }

        if type == kJSTypedArrayTypeArrayBuffer {
            if let wasmBridge {
                switch wasmBridge.resolveRawBuffer(bufferObjRef: objRef, in: context) {
                case let .live(ptr, len):
                    return len == 0 ? Data() : Data(bytes: ptr!, count: len)
                case .detachedOrStale:
                    return nil
                case .notWasmBuffer:
                    break
                }
            }
            let len = JSObjectGetArrayBufferByteLength(ctxRef, objRef, &exc)
            guard exc == nil else { return nil }
            if len == 0 { return Data() }
            guard let ptr = JSObjectGetArrayBufferBytesPtr(ctxRef, objRef, &exc), exc == nil else { return nil }
            return Data(bytes: ptr, count: len)
        }

        if type != kJSTypedArrayTypeNone {
            let len = JSObjectGetTypedArrayByteLength(ctxRef, objRef, &exc)
            guard exc == nil else { return nil }
            let offset = JSObjectGetTypedArrayByteOffset(ctxRef, objRef, &exc)
            guard exc == nil else { return nil }
            if let bufObj = JSObjectGetTypedArrayBuffer(ctxRef, objRef, &exc), exc == nil {
                if let wasmBridge {
                    switch wasmBridge.resolveRawBuffer(bufferObjRef: bufObj, in: context) {
                    case let .live(ptr, resolvedLen):
                        guard offset >= 0, len >= 0, offset <= resolvedLen, len <= resolvedLen - offset else {
                            return nil
                        }
                        if len == 0 { return Data() }
                        guard let ptr else { return nil }
                        return Data(bytes: ptr.advanced(by: offset), count: len)
                    case .detachedOrStale:
                        return nil
                    case .notWasmBuffer:
                        break
                    }
                }
                if len == 0 { return Data() }
                if let bufPtr = JSObjectGetArrayBufferBytesPtr(ctxRef, bufObj, &exc), exc == nil {
                    return Data(bytes: bufPtr.advanced(by: offset), count: len)
                }
            }
            if len == 0 { return Data() }
            if let ptr = JSObjectGetTypedArrayBytesPtr(ctxRef, objRef, &exc), exc == nil {
                return Data(bytes: ptr, count: len)
            }
        }

        // Fallback: array-like bytes
        if value.isArray, let arr = value.toArray() {
            let bytes = arr.compactMap { ($0 as? NSNumber).map { UInt8(truncating: $0) } }
            return Data(bytes)
        }
        return nil
    }

    private static func typedArrayMutableBytes(
        value: JSValue,
        in context: JSContext,
        wasmBridge: WebAssemblyBridge? = nil
    ) -> (pointer: UnsafeMutableRawPointer?, byteLength: Int)? {
        let ctxRef = context.jsGlobalContextRef
        guard !value.isNull && !value.isUndefined,
              let objRef = JSValueToObject(ctxRef, value.jsValueRef, nil)
        else {
            return nil
        }
        var exc: JSValueRef?
        let type = JSValueGetTypedArrayType(ctxRef, objRef, &exc)
        guard exc == nil, type != kJSTypedArrayTypeNone, type != kJSTypedArrayTypeArrayBuffer else {
            return nil
        }
        let len = JSObjectGetTypedArrayByteLength(ctxRef, objRef, &exc)
        guard exc == nil else { return nil }
        let offset = JSObjectGetTypedArrayByteOffset(ctxRef, objRef, &exc)
        guard exc == nil else { return nil }
        if let bufObj = JSObjectGetTypedArrayBuffer(ctxRef, objRef, &exc), exc == nil {
            if let wasmBridge {
                switch wasmBridge.resolveRawBuffer(bufferObjRef: bufObj, in: context) {
                case let .live(ptr, resolvedLen):
                    guard offset >= 0, len >= 0, offset <= resolvedLen, len <= resolvedLen - offset else {
                        return nil
                    }
                    if len == 0 {
                        return (nil, 0)
                    }
                    guard let ptr else { return nil }
                    return (ptr.advanced(by: offset), len)
                case .detachedOrStale:
                    return nil
                case .notWasmBuffer:
                    break
                }
            }
            if len == 0 {
                return (nil, 0)
            }
            if let bufPtr = JSObjectGetArrayBufferBytesPtr(ctxRef, bufObj, &exc), exc == nil {
                return (bufPtr.advanced(by: offset), len)
            }
        }
        if len == 0 {
            return (nil, 0)
        }
        guard let ptr = JSObjectGetTypedArrayBytesPtr(ctxRef, objRef, &exc), exc == nil else {
            return nil
        }
        return (ptr, len)
    }

    static func validateFetchURL(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            return "Fetch blocked: missing URL scheme"
        }
        if scheme == "file" {
            return "Fetch blocked: file:// URLs are forbidden"
        }
        guard scheme == "https" || scheme == "http" else {
            return "Fetch blocked: unsupported URL scheme '\(scheme)'"
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return "Fetch blocked: missing host"
        }
        if FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(host) {
            return "Fetch blocked: private, link-local, or metadata IP address '\(host)' is forbidden"
        }
        if scheme == "http" && !FetchURLSecurityPolicy.isLoopbackHost(host) {
            return "Fetch blocked: insecure http:// URL '\(url.absoluteString)' is only allowed for loopback hosts"
        }
        return nil
    }

    private static func extractArrayElements(_ val: JSValue) -> [JSValue] {
        guard !val.isNull && !val.isUndefined else { return [] }
        let len = Int(val.objectForKeyedSubscript("length")?.toInt32() ?? 0)
        guard len > 0 else { return [] }
        var out: [JSValue] = []
        out.reserveCapacity(len)
        for i in 0..<len {
            if let item = val.atIndex(i) {
                out.append(item)
            }
        }
        return out
    }

    static func monotonicNowNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let str = String(data: data, encoding: .utf8),
              str.count >= 2
        else { return nil }
        return String(str.dropFirst().dropLast())
    }

    // MARK: - Web Platform Globals JS Bootstrap

    private static let webGlobalsJS = """
    var globalThis = this;
    var global = globalThis;
    var self = globalThis;

    var __vaAlsStack = [];
    var __vaAlsNextId = 1;
    var __vaAlsDisabled = Object.create(null);
    var __vaAsyncIdCounter = 1;
    var __vaCurrentAsyncId = 1;
    var __vaCurrentTriggerAsyncId = 0;

    function __vaAlsCapture() {
        return __vaAlsStack.length > 0 ? __vaAlsStack[__vaAlsStack.length - 1] : null;
    }
    function __vaAlsGetActiveStoreMap() {
        var cur = __vaAlsCapture();
        return cur ? cur.stores : null;
    }
    function __vaAlsEnterFrame(stores, asyncId, triggerId) {
        __vaAlsStack.push({
            stores: stores,
            asyncId: asyncId !== undefined ? asyncId : __vaCurrentAsyncId,
            triggerId: triggerId !== undefined ? triggerId : __vaCurrentTriggerAsyncId
        });
        __vaCurrentAsyncId = __vaAlsStack[__vaAlsStack.length - 1].asyncId;
        __vaCurrentTriggerAsyncId = __vaAlsStack[__vaAlsStack.length - 1].triggerId;
    }
    function __vaAlsExitFrame() {
        __vaAlsStack.pop();
        if (__vaAlsStack.length > 0) {
            var top = __vaAlsStack[__vaAlsStack.length - 1];
            __vaCurrentAsyncId = top.asyncId;
            __vaCurrentTriggerAsyncId = top.triggerId;
        } else {
            __vaCurrentAsyncId = 1;
            __vaCurrentTriggerAsyncId = 0;
        }
    }
    function __vaAlsWrapCallback(fn, forcedFrame) {
        if (typeof fn !== "function") return fn;
        var parentFrame = forcedFrame !== undefined ? forcedFrame : __vaAlsCapture();
        var parentAsyncId = parentFrame ? parentFrame.asyncId : __vaCurrentAsyncId;
        var stores = parentFrame ? parentFrame.stores : null;
        if (!stores && parentAsyncId === 1) return fn;
        var childAsyncId = ++__vaAsyncIdCounter;
        var captured = {
            stores: stores,
            asyncId: childAsyncId,
            triggerId: parentAsyncId
        };
        return function() {
            __vaAlsEnterFrame(captured.stores, captured.asyncId, captured.triggerId);
            try {
                return fn.apply(this, arguments);
            } finally {
                __vaAlsExitFrame();
            }
        };
    }

    var __vaTraceRejections = Boolean(typeof __vaTraceRejectionsEnabled !== "undefined" && __vaTraceRejectionsEnabled);
    var __vaTrackedRejections = __vaTraceRejections ? new WeakMap() : null;
    var __vaPendingRejections = __vaTraceRejections ? [] : null;
    var __vaOrigPromiseThen = (typeof Promise === "function" && Promise.prototype) ? Promise.prototype.then : null;

    function __vaTrackRejection(p) {
        if (!__vaTraceRejections || !p || (typeof p !== "object" && typeof p !== "function")) {
            return p;
        }
        if (__vaTrackedRejections.has(p)) {
            return p;
        }
        var state = { handled: false, logged: false, rejected: false, reason: undefined };
        __vaTrackedRejections.set(p, state);
        if (__vaOrigPromiseThen) {
            try {
                __vaOrigPromiseThen.call(p, undefined, function(reason) {
                    if (!state.handled && !state.rejected) {
                        state.rejected = true;
                        state.reason = reason;
                        __vaPendingRejections.push({ promise: p, state: state });
                    }
                });
            } catch (_e) {}
        }
        return p;
    }

    function __vaFlushUnhandledRejections() {
        if (!__vaTraceRejections || !__vaPendingRejections || __vaPendingRejections.length === 0) {
            return;
        }
        var items = __vaPendingRejections.splice(0, __vaPendingRejections.length);
        for (var i = 0; i < items.length; i++) {
            var entry = items[i];
            if (!entry.state.handled && !entry.state.logged) {
                entry.state.logged = true;
                var reason = entry.state.reason;
                entry.state.reason = undefined;
                __vaStderr("UnhandledPromiseRejection: " + __vaFormatArg(reason));
            } else {
                entry.state.reason = undefined;
            }
        }
    }

    (function() {
        if (typeof Promise !== "function" || !Promise.prototype || Promise.prototype.__vaAlsWrapped) return;
        var origThen = Promise.prototype.then;
        __vaOrigPromiseThen = origThen;
        Promise.prototype.then = function(onFulfilled, onRejected) {
            var f = typeof onFulfilled === "function" ? __vaAlsWrapCallback(onFulfilled) : onFulfilled;
            var r = typeof onRejected === "function" ? __vaAlsWrapCallback(onRejected) : onRejected;
            if (!__vaTraceRejections) {
                return origThen.call(this, f, r);
            }
            var next = origThen.call(this, f, r);
            var state = __vaTrackedRejections.get(this);
            if (state) {
                state.handled = true;
            }
            return __vaTrackRejection(next);
        };
        if (__vaTraceRejections && typeof Promise.reject === "function") {
            var origReject = Promise.reject;
            Promise.reject = function(reason) {
                var p = origReject.call(this, reason);
                return __vaTrackRejection(p);
            };
        }
        Promise.prototype.__vaAlsWrapped = true;
    })();

    var __vaMicrotasks = [];
    function queueMicrotask(fn) {
        if (typeof fn !== "function") throw new TypeError("queueMicrotask requires a function");
        __vaMicrotasks.push(__vaAlsWrapCallback(fn));
    }
    function __vaDrainMicrotasks() {
        var guard = 0;
        while (__vaMicrotasks.length > 0 && guard < 100000) {
            guard++;
            var batch = __vaMicrotasks.splice(0, __vaMicrotasks.length);
            for (var i = 0; i < batch.length; i++) {
                batch[i]();
            }
        }
    }

    function TimeoutHandle(id) {
        this._id = id;
        this._isTimer = true;
    }
    TimeoutHandle.prototype.ref = function() {
        __vaSetTimerRef(this._id, true);
        return this;
    };
    TimeoutHandle.prototype.unref = function() {
        __vaSetTimerRef(this._id, false);
        return this;
    };
    TimeoutHandle.prototype.hasRef = function() { return true; };
    TimeoutHandle.prototype[Symbol.toPrimitive] = function() { return this._id; };

    function setTimeout(fn, delay) {
        if (typeof fn !== "function") throw new TypeError("setTimeout requires a function");
        var args = Array.prototype.slice.call(arguments, 2);
        var id = __vaScheduleTimer(__vaAlsWrapCallback(fn), Number(delay) || 0, args, false);
        return new TimeoutHandle(id);
    }
    function clearTimeout(handle) {
        if (handle === null || handle === undefined) return;
        var id = (typeof handle === "object" && handle._id !== undefined) ? handle._id : Number(handle);
        if (!isNaN(id)) __vaClearTimer(id);
    }
    function setInterval(fn, delay) {
        if (typeof fn !== "function") throw new TypeError("setInterval requires a function");
        var args = Array.prototype.slice.call(arguments, 2);
        var id = __vaScheduleTimer(__vaAlsWrapCallback(fn), Number(delay) || 0, args, true);
        return new TimeoutHandle(id);
    }
    function clearInterval(handle) {
        clearTimeout(handle);
    }
    function setImmediate(fn) {
        if (typeof fn !== "function") throw new TypeError("setImmediate requires a function");
        var args = Array.prototype.slice.call(arguments, 1);
        var id = __vaScheduleImmediate(__vaAlsWrapCallback(fn), args);
        return { _id: id, ref: function() { return this; }, unref: function() { return this; } };
    }
    function clearImmediate(handle) {
        if (handle === null || handle === undefined) return;
        var id = (typeof handle === "object" && handle._id !== undefined) ? handle._id : Number(handle);
        if (!isNaN(id)) __vaClearImmediate(id);
    }

    function __vaFormatArg(v) {
        if (v === null) return "null";
        if (v === undefined) return "undefined";
        if (typeof v === "string") return v;
        if (typeof v === "bigint") return v.toString() + "n";
        if (typeof v === "symbol") return String(v);
        if (typeof v === "function") return "[Function: " + (v.name || "anonymous") + "]";
        if (v instanceof Error) return v.stack ? String(v.name + ": " + v.message + "\\n" + v.stack) : (v.name + ": " + v.message);
        if (typeof v === "object") {
            try { return JSON.stringify(v); } catch (_) { return String(v); }
        }
        return String(v);
    }

    var __vaConsoleTimers = Object.create(null);
    var console = {
        log: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) parts.push(__vaFormatArg(arguments[i]));
            __vaStdout(parts.join(" "));
        },
        info: function() { console.log.apply(console, arguments); },
        debug: function() { console.log.apply(console, arguments); },
        warn: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) parts.push(__vaFormatArg(arguments[i]));
            __vaStderr(parts.join(" "));
        },
        error: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) parts.push(__vaFormatArg(arguments[i]));
            __vaStderr(parts.join(" "));
        },
        table: function(data) {
            __vaStdout(__vaFormatArg(data));
        },
        time: function(label) {
            var key = label === undefined ? "default" : String(label);
            __vaConsoleTimers[key] = __vaPerfNow();
        },
        timeEnd: function(label) {
            var key = label === undefined ? "default" : String(label);
            if (__vaConsoleTimers[key] !== undefined) {
                var elapsed = __vaPerfNow() - __vaConsoleTimers[key];
                delete __vaConsoleTimers[key];
                __vaStdout(key + ": " + elapsed.toFixed(3) + "ms");
            }
        },
        assert: function(cond) {
            if (!cond) {
                var args = Array.prototype.slice.call(arguments, 1);
                var msg = args.length > 0 ? args.map(__vaFormatArg).join(" ") : "Assertion failed";
                __vaStderr("Assertion failed: " + msg);
            }
        },
        trace: function() {
            var args = Array.prototype.slice.call(arguments);
            var msg = args.length > 0 ? args.map(__vaFormatArg).join(" ") : "Trace";
            __vaStderr("Trace: " + msg + "\\n" + (new Error().stack || ""));
        }
    };

    var performance = {
        now: function() { return __vaPerfNow(); },
        timeOrigin: Date.now()
    };

    var crypto = {
        randomUUID: function() { return __vaRandomUUID(); },
        getRandomValues: function(typedArray) { return __vaGetRandomValues(typedArray); }
    };

    (function() {
    function atob(str) { return __vaBase64Decode(String(str)); }
    function btoa(str) { return __vaBase64Encode(String(str)); }

    function TextEncoder() {
        this.encoding = "utf-8";
    }
    TextEncoder.prototype.encode = function(input) {
        return __vaUTF8Encode(input === undefined ? "" : String(input));
    };
    TextEncoder.prototype.encodeInto = function(source, destination) {
        var bytes = this.encode(source);
        var count = Math.min(bytes.length, destination.length);
        destination.set(bytes.subarray(0, count));
        return { read: String(source).length, written: count };
    };

    function TextDecoder(label) {
        this.encoding = (label ? String(label).toLowerCase() : "utf-8");
        this.fatal = false;
        this.ignoreBOM = false;
    }
    TextDecoder.prototype.decode = function(input) {
        if (input === undefined || input === null) return "";
        return __vaUTF8Decode(input);
    };

    function DOMException(message, name) {
        var err = new Error(message || "");
        err.name = name || "Error";
        Object.setPrototypeOf(err, DOMException.prototype);
        return err;
    }
    DOMException.prototype = Object.create(Error.prototype);
    DOMException.prototype.constructor = DOMException;

    function AbortSignal() {
        this.aborted = false;
        this.reason = undefined;
        this.onabort = null;
        this._listeners = [];
    }
    AbortSignal.prototype.addEventListener = function(type, fn) {
        if (type === "abort" && typeof fn === "function") this._listeners.push(fn);
    };
    AbortSignal.prototype.removeEventListener = function(type, fn) {
        if (type === "abort") this._listeners = this._listeners.filter(function(f) { return f !== fn; });
    };
    AbortSignal.prototype.throwIfAborted = function() {
        if (this.aborted) throw this.reason;
    };
    AbortSignal.prototype._triggerAbort = function(reason) {
        if (this.aborted) return;
        this.aborted = true;
        this.reason = reason !== undefined ? reason : new DOMException("The operation was aborted.", "AbortError");
        var ev = { type: "abort", target: this };
        if (typeof this.onabort === "function") this.onabort(ev);
        var list = this._listeners.slice();
        for (var i = 0; i < list.length; i++) list[i](ev);
    };
    AbortSignal.abort = function(reason) {
        var s = new AbortSignal();
        s._triggerAbort(reason);
        return s;
    };
    AbortSignal.timeout = function(ms) {
        var c = new AbortController();
        var h = setTimeout(function() {
            c.abort(new DOMException("The operation timed out.", "TimeoutError"));
        }, ms);
        if (h && h.unref) h.unref();
        return c.signal;
    };
    AbortSignal.any = function(signals) {
        var list = [];
        if (signals && typeof signals[Symbol.iterator] === "function") {
            var iter = signals[Symbol.iterator]();
            while (true) {
                var step = iter.next();
                if (step.done) break;
                list.push(step.value);
            }
        } else {
            throw new TypeError("AbortSignal.any requires an iterable of AbortSignal objects");
        }
        var composite = new AbortSignal();
        for (var i = 0; i < list.length; i++) {
            var sig = list[i];
            if (!(sig instanceof AbortSignal)) {
                throw new TypeError("Failed to execute 'any' on 'AbortSignal': member is not of type AbortSignal.");
            }
            if (sig.aborted) {
                composite._triggerAbort(sig.reason);
                return composite;
            }
        }
        for (var j = 0; j < list.length; j++) {
            (function(s) {
                s.addEventListener("abort", function() {
                    composite._triggerAbort(s.reason);
                });
            })(list[j]);
        }
        return composite;
    };

    function AbortController() {
        this.signal = new AbortSignal();
    }
    AbortController.prototype.abort = function(reason) {
        this.signal._triggerAbort(reason);
    };

    function URLSearchParams(init) {
        Object.defineProperty(this, "_entries", {
            value: [],
            writable: true,
            configurable: true,
            enumerable: false
        });
        Object.defineProperty(this, "_onChange", {
            value: null,
            writable: true,
            configurable: true,
            enumerable: false
        });
        if (typeof init === "string") {
            var q = init.charAt(0) === "?" ? init.slice(1) : init;
            if (q.length > 0) {
                var pairs = q.split("&");
                for (var i = 0; i < pairs.length; i++) {
                    var idx = pairs[i].indexOf("=");
                    var k = idx >= 0 ? pairs[i].slice(0, idx) : pairs[i];
                    var v = idx >= 0 ? pairs[i].slice(idx + 1) : "";
                    this._entries.push([
                        decodeURIComponent(k.replace(/\\+/g, " ")),
                        decodeURIComponent(v.replace(/\\+/g, " "))
                    ]);
                }
            }
        } else if (init instanceof URLSearchParams) {
            for (var p = 0; p < init._entries.length; p++) {
                this._entries.push([init._entries[p][0], init._entries[p][1]]);
            }
        } else if (Array.isArray(init)) {
            for (var j = 0; j < init.length; j++) {
                var arrPair = Array.from(init[j]);
                if (arrPair.length !== 2) throw new TypeError("URLSearchParams requires sequence pairs of length 2");
                this._entries.push([String(arrPair[0]), String(arrPair[1])]);
            }
        } else if (init && typeof init === "object" && typeof init[Symbol.iterator] === "function") {
            var iter = init[Symbol.iterator]();
            while (true) {
                var step = iter.next();
                if (step.done) break;
                var pair = Array.from(step.value);
                if (pair.length !== 2) throw new TypeError("URLSearchParams requires sequence pairs of length 2");
                this._entries.push([String(pair[0]), String(pair[1])]);
            }
        } else if (init && typeof init === "object") {
            var keys = Object.keys(init);
            for (var m = 0; m < keys.length; m++) {
                this._entries.push([keys[m], String(init[keys[m]])]);
            }
        }
    }
    Object.defineProperty(URLSearchParams.prototype, "size", {
        enumerable: true,
        configurable: true,
        get: function() { return this._entries.length; }
    });
    URLSearchParams.prototype.append = function(name, value) {
        this._entries.push([String(name), String(value)]);
        if (this._onChange) this._onChange();
    };
    URLSearchParams.prototype.delete = function(name, value) {
        var key = String(name);
        var hasVal = arguments.length >= 2 && value !== undefined;
        var valStr = hasVal ? String(value) : "";
        this._entries = this._entries.filter(function(e) {
            if (e[0] !== key) return true;
            return hasVal ? (e[1] !== valStr) : false;
        });
        if (this._onChange) this._onChange();
    };
    URLSearchParams.prototype.get = function(name) {
        var key = String(name);
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === key) return this._entries[i][1];
        }
        return null;
    };
    URLSearchParams.prototype.getAll = function(name) {
        var key = String(name);
        var out = [];
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === key) out.push(this._entries[i][1]);
        }
        return out;
    };
    URLSearchParams.prototype.has = function(name, value) {
        var key = String(name);
        var hasVal = arguments.length >= 2 && value !== undefined;
        var valStr = hasVal ? String(value) : "";
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === key) {
                if (!hasVal || this._entries[i][1] === valStr) return true;
            }
        }
        return false;
    };
    URLSearchParams.prototype.set = function(name, value) {
        var key = String(name);
        var val = String(value);
        var replaced = false;
        var next = [];
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === key) {
                if (!replaced) {
                    next.push([key, val]);
                    replaced = true;
                }
            } else {
                next.push(this._entries[i]);
            }
        }
        if (!replaced) next.push([key, val]);
        this._entries = next;
        if (this._onChange) this._onChange();
    };
    URLSearchParams.prototype.sort = function() {
        this._entries.sort(function(a, b) { return a[0] < b[0] ? -1 : (a[0] > b[0] ? 1 : 0); });
        if (this._onChange) this._onChange();
    };
    URLSearchParams.prototype.toString = function() {
        return this._entries.map(function(e) {
            return encodeURIComponent(e[0]).replace(/%20/g, "+") + "=" + encodeURIComponent(e[1]).replace(/%20/g, "+");
        }).join("&");
    };
    URLSearchParams.prototype.forEach = function(cb, thisArg) {
        for (var i = 0; i < this._entries.length; i++) cb.call(thisArg, this._entries[i][1], this._entries[i][0], this);
    };
    URLSearchParams.prototype.entries = function() { return this._entries[Symbol.iterator](); };
    URLSearchParams.prototype.keys = function() { return this._entries.map(function(e) { return e[0]; })[Symbol.iterator](); };
    URLSearchParams.prototype.values = function() { return this._entries.map(function(e) { return e[1]; })[Symbol.iterator](); };
    URLSearchParams.prototype[Symbol.iterator] = function() { return this.entries(); };

    function URL(input, base) {
        var parsed = __vaParseURL(String(input), base !== undefined && base !== null ? String(base) : null);
        if (!parsed) throw new TypeError("Invalid URL: " + input);
        Object.defineProperty(this, "_parts", {
            value: {
                protocol: parsed.protocol,
                username: parsed.username,
                password: parsed.password,
                hostname: parsed.hostname,
                port: parsed.port,
                host: parsed.host,
                origin: parsed.origin,
                pathname: parsed.pathname,
                search: parsed.search,
                hash: parsed.hash,
                href: parsed.href
            },
            writable: true,
            configurable: true,
            enumerable: false
        });
        var sp = new URLSearchParams(parsed.search);
        Object.defineProperty(this, "_searchParams", {
            value: sp,
            writable: true,
            configurable: true,
            enumerable: false
        });
        var self = this;
        sp._onChange = function() {
            var serialized = sp.toString();
            self._parts.search = serialized ? ("?" + serialized) : "";
            self._syncHref();
        };
    }
    Object.defineProperty(URL.prototype, "_syncHref", {
        enumerable: false,
        configurable: true,
        writable: true,
        value: function() {
            var p = this._parts;
            p.host = p.port ? (p.hostname + ":" + p.port) : p.hostname;
            if (p.protocol === "http:" || p.protocol === "https:") {
                p.origin = p.protocol + "//" + p.host;
            } else {
                p.origin = "null";
            }
            var auth = "";
            if (p.username || p.password) {
                auth = p.username + (p.password ? (":" + p.password) : "") + "@";
            }
            var authority = (p.protocol === "http:" || p.protocol === "https:" || p.protocol === "file:" || p.host || auth)
                ? ("//" + auth + p.host)
                : "";
            p.href = p.protocol + authority + p.pathname + p.search + p.hash;
        }
    });
    Object.defineProperty(URL.prototype, "_resyncSearchParams", {
        enumerable: false,
        configurable: true,
        writable: true,
        value: function(rawSearch) {
            var tmp = new URLSearchParams(rawSearch);
            this._searchParams._entries = tmp._entries;
        }
    });
    Object.defineProperty(URL.prototype, "href", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.href; },
        set: function(v) {
            var parsed = __vaParseURL(String(v), null);
            if (!parsed) throw new TypeError("Invalid URL: " + v);
            var p = this._parts;
            p.protocol = parsed.protocol;
            p.username = parsed.username;
            p.password = parsed.password;
            p.hostname = parsed.hostname;
            p.port = parsed.port;
            p.host = parsed.host;
            p.origin = parsed.origin;
            p.pathname = parsed.pathname;
            p.search = parsed.search;
            p.hash = parsed.hash;
            p.href = parsed.href;
            this._resyncSearchParams(parsed.search);
        }
    });
    Object.defineProperty(URL.prototype, "protocol", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.protocol; },
        set: function(v) {
            var s = String(v).toLowerCase();
            if (!s) return;
            if (s.charAt(s.length - 1) !== ":") s += ":";
            this._parts.protocol = s;
            this._syncHref();
        }
    });
    Object.defineProperty(URL.prototype, "username", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.username; },
        set: function(v) { this._parts.username = String(v); this._syncHref(); }
    });
    Object.defineProperty(URL.prototype, "password", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.password; },
        set: function(v) { this._parts.password = String(v); this._syncHref(); }
    });
    Object.defineProperty(URL.prototype, "hostname", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.hostname; },
        set: function(v) { this._parts.hostname = String(v).toLowerCase(); this._syncHref(); }
    });
    Object.defineProperty(URL.prototype, "port", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.port; },
        set: function(v) {
            var s = String(v).trim();
            if (s === "" || /^\\d+$/.test(s)) {
                this._parts.port = s;
                this._syncHref();
            }
        }
    });
    Object.defineProperty(URL.prototype, "host", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.host; },
        set: function(v) {
            var s = String(v);
            var idx = s.lastIndexOf(":");
            if (idx >= 0 && /^\\d*$/.test(s.slice(idx + 1)) && s.indexOf("]") < idx) {
                this._parts.hostname = s.slice(0, idx).toLowerCase();
                this._parts.port = s.slice(idx + 1);
            } else {
                this._parts.hostname = s.toLowerCase();
                this._parts.port = "";
            }
            this._syncHref();
        }
    });
    Object.defineProperty(URL.prototype, "origin", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.origin; }
    });
    Object.defineProperty(URL.prototype, "pathname", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.pathname; },
        set: function(v) {
            var s = String(v);
            var proto = this._parts.protocol;
            var needsSlash = proto === "http:" || proto === "https:" || proto === "file:";
            if (s && s.charAt(0) !== "/" && needsSlash) s = "/" + s;
            if (!s && needsSlash) s = "/";
            this._parts.pathname = s;
            this._syncHref();
        }
    });
    Object.defineProperty(URL.prototype, "search", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.search; },
        set: function(v) {
            var s = String(v);
            if (!s || s === "?") {
                this._parts.search = "";
            } else {
                this._parts.search = s.charAt(0) === "?" ? s : ("?" + s);
            }
            this._resyncSearchParams(this._parts.search);
            this._syncHref();
        }
    });
    Object.defineProperty(URL.prototype, "hash", {
        enumerable: true,
        configurable: true,
        get: function() { return this._parts.hash; },
        set: function(v) {
            var s = String(v);
            if (!s || s === "#") {
                this._parts.hash = "";
            } else {
                this._parts.hash = s.charAt(0) === "#" ? s : ("#" + s);
            }
            this._syncHref();
        }
    });
    Object.defineProperty(URL.prototype, "searchParams", {
        enumerable: true,
        configurable: true,
        get: function() { return this._searchParams; }
    });
    URL.prototype.toString = function() { return this.href; };
    URL.prototype.toJSON = function() { return this.href; };

    function Headers(init) {
        this._map = Object.create(null);
        if (init instanceof Headers) {
            init.forEach(function(v, k) { this.append(k, v); }, this);
        } else if (Array.isArray(init)) {
            for (var i = 0; i < init.length; i++) {
                if (init[i] && init[i].length >= 2) this.append(init[i][0], init[i][1]);
            }
        } else if (init && typeof init === "object") {
            var keys = Object.keys(init);
            for (var j = 0; j < keys.length; j++) this.set(keys[j], init[keys[j]]);
        }
    }
    Headers.prototype.append = function(name, value) {
        var k = String(name).toLowerCase();
        var v = String(value);
        this._map[k] = this._map[k] !== undefined ? (this._map[k] + ", " + v) : v;
    };
    Headers.prototype.set = function(name, value) {
        this._map[String(name).toLowerCase()] = String(value);
    };
    Headers.prototype.get = function(name) {
        var k = String(name).toLowerCase();
        return this._map[k] !== undefined ? this._map[k] : null;
    };
    Headers.prototype.has = function(name) {
        return this._map[String(name).toLowerCase()] !== undefined;
    };
    Headers.prototype.delete = function(name) {
        delete this._map[String(name).toLowerCase()];
    };
    Headers.prototype.forEach = function(cb, thisArg) {
        var keys = Object.keys(this._map);
        for (var i = 0; i < keys.length; i++) cb.call(thisArg, this._map[keys[i]], keys[i], this);
    };
    Headers.prototype.entries = function() {
        var selfMap = this._map;
        return Object.keys(selfMap).map(function(k) { return [k, selfMap[k]]; })[Symbol.iterator]();
    };
    Headers.prototype.keys = function() { return Object.keys(this._map)[Symbol.iterator](); };
    Headers.prototype.values = function() {
        var selfMap = this._map;
        return Object.keys(selfMap).map(function(k) { return selfMap[k]; })[Symbol.iterator]();
    };
    Headers.prototype[Symbol.iterator] = function() { return this.entries(); };
    Headers.prototype._toPairs = function() {
        var selfMap = this._map;
        return Object.keys(selfMap).map(function(k) { return [k, selfMap[k]]; });
    };

    function Blob(blobParts, options) {
        options = options || {};
        this.type = options.type !== undefined ? String(options.type).toLowerCase() : "";
        var chunks = [];
        var total = 0;
        if (blobParts !== undefined && blobParts !== null) {
            if (typeof blobParts[Symbol.iterator] !== "function") {
                throw new TypeError("Blob constructor requires an iterable sequence");
            }
            var iter = blobParts[Symbol.iterator]();
            while (true) {
                var step = iter.next();
                if (step.done) break;
                var part = step.value;
                var bytes;
                if (part instanceof Blob) {
                    bytes = part._bytes;
                } else if (part instanceof ArrayBuffer) {
                    bytes = new Uint8Array(part);
                } else if (ArrayBuffer.isView(part)) {
                    bytes = new Uint8Array(part.buffer, part.byteOffset, part.byteLength);
                } else {
                    bytes = __vaUTF8Encode(String(part));
                }
                chunks.push(bytes);
                total += bytes.length;
            }
        }
        var combined = new Uint8Array(total);
        var offset = 0;
        for (var i = 0; i < chunks.length; i++) {
            combined.set(chunks[i], offset);
            offset += chunks[i].length;
        }
        this._bytes = combined;
        this.size = total;
    }
    Blob.prototype.text = function() {
        return Promise.resolve(__vaUTF8Decode(this._bytes));
    };
    Blob.prototype.arrayBuffer = function() {
        return Promise.resolve(this._bytes.slice().buffer);
    };
    Blob.prototype.bytes = function() {
        return Promise.resolve(new Uint8Array(this._bytes));
    };
    Blob.prototype.slice = function(start, end, contentType) {
        var len = this._bytes.length;
        var s = start === undefined ? 0 : (start < 0 ? Math.max(len + start, 0) : Math.min(start, len));
        var e = end === undefined ? len : (end < 0 ? Math.max(len + end, 0) : Math.min(end, len));
        var sliced = e > s ? this._bytes.subarray(s, e) : new Uint8Array(0);
        return new Blob([sliced], { type: contentType !== undefined ? String(contentType) : "" });
    };
    Blob.prototype.stream = function() {
        var data = new Uint8Array(this._bytes);
        if (typeof globalThis.ReadableStream === "function") {
            return new globalThis.ReadableStream({
                start: function(controller) {
                    if (data.length > 0) controller.enqueue(data);
                    controller.close();
                }
            });
        }
        return {
            getReader: function() {
                var done = false;
                return {
                    read: function() {
                        if (done || data.length === 0) {
                            done = true;
                            return Promise.resolve({ done: true, value: undefined });
                        }
                        done = true;
                        return Promise.resolve({ done: false, value: data });
                    },
                    releaseLock: function() {}
                };
            }
        };
    };

    function File(fileBits, fileName, options) {
        if (arguments.length < 2) {
            throw new TypeError("Failed to construct 'File': 2 arguments required");
        }
        options = options || {};
        Blob.call(this, fileBits, options);
        this.name = String(fileName);
        this.lastModified = options.lastModified !== undefined ? Number(options.lastModified) : Date.now();
    }
    File.prototype = Object.create(Blob.prototype);
    File.prototype.constructor = File;

    function FormData() {
        this._entries = [];
    }
    FormData.prototype._normalizeValue = function(value, filename) {
        if (value instanceof File) {
            if (filename !== undefined) {
                return new File([value._bytes], String(filename), { type: value.type, lastModified: value.lastModified });
            }
            return value;
        }
        if (value instanceof Blob) {
            var name = filename !== undefined ? String(filename) : "blob";
            return new File([value._bytes], name, { type: value.type });
        }
        return String(value);
    };
    FormData.prototype.append = function(name, value, filename) {
        this._entries.push([String(name), this._normalizeValue(value, filename)]);
    };
    FormData.prototype.set = function(name, value, filename) {
        var k = String(name);
        var val = this._normalizeValue(value, filename);
        var replaced = false;
        var next = [];
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === k) {
                if (!replaced) {
                    next.push([k, val]);
                    replaced = true;
                }
            } else {
                next.push(this._entries[i]);
            }
        }
        if (!replaced) next.push([k, val]);
        this._entries = next;
    };
    FormData.prototype.delete = function(name) {
        var k = String(name);
        this._entries = this._entries.filter(function(e) { return e[0] !== k; });
    };
    FormData.prototype.get = function(name) {
        var k = String(name);
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === k) return this._entries[i][1];
        }
        return null;
    };
    FormData.prototype.getAll = function(name) {
        var k = String(name);
        var out = [];
        for (var i = 0; i < this._entries.length; i++) {
            if (this._entries[i][0] === k) out.push(this._entries[i][1]);
        }
        return out;
    };
    FormData.prototype.has = function(name) {
        return this.get(name) !== null;
    };
    FormData.prototype.forEach = function(cb, thisArg) {
        for (var i = 0; i < this._entries.length; i++) {
            cb.call(thisArg, this._entries[i][1], this._entries[i][0], this);
        }
    };
    FormData.prototype.entries = function() {
        return this._entries.slice()[Symbol.iterator]();
    };
    FormData.prototype.keys = function() {
        return this._entries.map(function(e) { return e[0]; })[Symbol.iterator]();
    };
    FormData.prototype.values = function() {
        return this._entries.map(function(e) { return e[1]; })[Symbol.iterator]();
    };
    FormData.prototype[Symbol.iterator] = function() {
        return this.entries();
    };

    function __vaSerializeFormData(fd) {
        var boundary = "----VibeArborFormBoundary" + Math.random().toString(16).slice(2);
        var parts = [];
        var total = 0;
        function pushBytes(b) {
            parts.push(b);
            total += b.length;
        }
        for (var i = 0; i < fd._entries.length; i++) {
            var name = fd._entries[i][0].replace(/["\\r\\n]/g, "_");
            var val = fd._entries[i][1];
            if (val instanceof Blob) {
                var fname = (val.name || "blob").replace(/["\\r\\n]/g, "_");
                var ctype = val.type || "application/octet-stream";
                pushBytes(__vaUTF8Encode("--" + boundary + "\\r\\nContent-Disposition: form-data; name=\\"" + name + "\\"; filename=\\"" + fname + "\\"\\r\\nContent-Type: " + ctype + "\\r\\n\\r\\n"));
                pushBytes(val._bytes);
                pushBytes(__vaUTF8Encode("\\r\\n"));
            } else {
                pushBytes(__vaUTF8Encode("--" + boundary + "\\r\\nContent-Disposition: form-data; name=\\"" + name + "\\"\\r\\n\\r\\n" + String(val) + "\\r\\n"));
            }
        }
        pushBytes(__vaUTF8Encode("--" + boundary + "--\\r\\n"));
        var out = new Uint8Array(total);
        var off = 0;
        for (var j = 0; j < parts.length; j++) {
            out.set(parts[j], off);
            off += parts[j].length;
        }
        return { bytes: out, contentType: "multipart/form-data; boundary=" + boundary };
    }

    function __vaBodyToBytesWithContentType(body) {
        if (body === null || body === undefined) return { bytes: new Uint8Array(0), contentType: null };
        if (body instanceof FormData) return __vaSerializeFormData(body);
        if (body instanceof Blob) return { bytes: new Uint8Array(body._bytes), contentType: body.type || null };
        if (body instanceof URLSearchParams) return { bytes: __vaUTF8Encode(body.toString()), contentType: "application/x-www-form-urlencoded;charset=UTF-8" };
        if (body instanceof Uint8Array) return { bytes: new Uint8Array(body), contentType: null };
        if (body instanceof ArrayBuffer) return { bytes: new Uint8Array(body.slice(0)), contentType: null };
        return { bytes: __vaUTF8Encode(String(body)), contentType: null };
    }

    function __vaBodyToBytes(body) {
        return __vaBodyToBytesWithContentType(body).bytes;
    }

    function __vaIsReadableStream(body) {
        return Boolean(body && typeof body === "object" && typeof body.getReader === "function");
    }

    function __vaDrainReadableStream(stream) {
        var reader;
        try {
            reader = stream.getReader();
        } catch (err) {
            return Promise.reject(err);
        }
        var chunks = [];
        var totalLen = 0;
        function pump() {
            return reader.read().then(function(step) {
                if (step && step.done) {
                    try { if (typeof reader.releaseLock === "function") reader.releaseLock(); } catch (_) {}
                    var combined = new Uint8Array(totalLen);
                    var offset = 0;
                    for (var i = 0; i < chunks.length; i++) {
                        combined.set(chunks[i], offset);
                        offset += chunks[i].length;
                    }
                    return combined;
                }
                var val = step ? step.value : undefined;
                if (val !== undefined && val !== null) {
                    var bytes;
                    if (val instanceof Uint8Array) {
                        bytes = val;
                    } else if (val instanceof ArrayBuffer) {
                        bytes = new Uint8Array(val);
                    } else if (ArrayBuffer.isView(val)) {
                        bytes = new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
                    } else if (typeof val === "string") {
                        bytes = __vaUTF8Encode(val);
                    } else {
                        bytes = __vaUTF8Encode(String(val));
                    }
                    if (bytes.length > 0) {
                        chunks.push(bytes);
                        totalLen += bytes.length;
                    }
                }
                return pump();
            }, function(err) {
                try { if (typeof reader.releaseLock === "function") reader.releaseLock(); } catch (_) {}
                throw err;
            });
        }
        return pump();
    }

    function __vaMakeLazyBodyStream(bytes) {
        if (!bytes || bytes.length === 0 || typeof ReadableStream !== "function") return null;
        return new ReadableStream({
            start: function(controller) {
                controller.enqueue(new Uint8Array(bytes));
                controller.close();
            }
        });
    }

    function Request(input, init) {
        init = init || {};
        if (input instanceof Request) {
            this.url = input.url;
            this.method = (init.method || input.method || "GET").toUpperCase();
            this.headers = new Headers(init.headers || input.headers);
            if (init.body !== undefined) {
                if (__vaIsReadableStream(init.body)) {
                    this._bodyStream = init.body;
                    this._bodyBytes = null;
                } else {
                    var parsedBody = __vaBodyToBytesWithContentType(init.body);
                    this._bodyStream = null;
                    this._bodyBytes = init.body === null ? null : parsedBody.bytes;
                    if (parsedBody.contentType && !this.headers.has("content-type")) {
                        this.headers.set("content-type", parsedBody.contentType);
                    }
                }
            } else if (input._bodyStream) {
                if (input.bodyUsed) throw new TypeError("Request body is already used");
                if (typeof input._bodyStream.tee === "function") {
                    var branches = input._bodyStream.tee();
                    input._bodyStream = branches[0];
                    this._bodyStream = branches[1];
                } else {
                    this._bodyStream = input._bodyStream;
                }
                this._bodyBytes = null;
            } else {
                this._bodyStream = null;
                this._bodyBytes = input._bodyBytes ? new Uint8Array(input._bodyBytes) : null;
            }
            this.signal = init.signal || input.signal || null;
            this.redirect = init.redirect || input.redirect || "follow";
        } else {
            this.url = String(input);
            this.method = (init.method || "GET").toUpperCase();
            this.headers = new Headers(init.headers);
            if (init.body !== undefined && init.body !== null) {
                if (__vaIsReadableStream(init.body)) {
                    this._bodyStream = init.body;
                    this._bodyBytes = null;
                } else {
                    var parsedInitBody = __vaBodyToBytesWithContentType(init.body);
                    this._bodyStream = null;
                    this._bodyBytes = parsedInitBody.bytes;
                    if (parsedInitBody.contentType && !this.headers.has("content-type")) {
                        this.headers.set("content-type", parsedInitBody.contentType);
                    }
                }
            } else {
                this._bodyStream = null;
                this._bodyBytes = null;
            }
            this.signal = init.signal || null;
            this.redirect = init.redirect || "follow";
        }
        this.bodyUsed = false;
    }
    Object.defineProperty(Request.prototype, "body", {
        enumerable: true,
        configurable: true,
        get: function() {
            if (this._bodyStream) return this._bodyStream;
            if (this._bodyBytes && this._bodyBytes.length > 0) {
                this._bodyStream = __vaMakeLazyBodyStream(this._bodyBytes);
                return this._bodyStream;
            }
            return null;
        }
    });
    Request.prototype._readBodyBytes = function() {
        if (this._bodyStream) {
            if (this.bodyUsed) return Promise.reject(new TypeError("Request body is already used"));
            this.bodyUsed = true;
            return __vaDrainReadableStream(this._bodyStream);
        }
        this.bodyUsed = true;
        return Promise.resolve(this._bodyBytes ? new Uint8Array(this._bodyBytes) : new Uint8Array(0));
    };
    Request.prototype.text = function() {
        return this._readBodyBytes().then(function(bytes) { return __vaUTF8Decode(bytes); });
    };
    Request.prototype.json = function() {
        return this.text().then(function(t) { return JSON.parse(t); });
    };
    Request.prototype.arrayBuffer = function() {
        return this._readBodyBytes().then(function(bytes) { return bytes.slice().buffer; });
    };
    Request.prototype.bytes = function() {
        return this._readBodyBytes();
    };
    Request.prototype.blob = function() {
        var ctype = this.headers.get("content-type") || "";
        return this._readBodyBytes().then(function(bytes) { return new Blob([bytes], { type: ctype }); });
    };
    Request.prototype.formData = function() {
        var ctype = this.headers.get("content-type") || "";
        return this.text().then(function(txt) {
            var fd = new FormData();
            if (ctype.indexOf("application/x-www-form-urlencoded") >= 0) {
                var usp = new URLSearchParams(txt);
                usp.forEach(function(v, k) { fd.append(k, v); });
            }
            return fd;
        });
    };
    Request.prototype.clone = function() {
        if (this.bodyUsed) throw new TypeError("Request body is already used");
        return new Request(this);
    };

    function Response(body, init) {
        init = init || {};
        this.status = init.status !== undefined ? Number(init.status) : 200;
        this.statusText = init.statusText !== undefined ? String(init.statusText) : "";
        this.ok = this.status >= 200 && this.status <= 299;
        this.headers = new Headers(init.headers);
        this.url = init.url || "";
        this.redirected = Boolean(init.redirected);
        this.bodyUsed = false;
        if (__vaIsReadableStream(body)) {
            this._bodyStream = body;
            this._bodyBytes = null;
        } else if (body === null || body === undefined) {
            this._bodyStream = null;
            this._bodyBytes = null;
        } else {
            var parsedBody = __vaBodyToBytesWithContentType(body);
            this._bodyStream = null;
            this._bodyBytes = parsedBody.bytes;
            if (parsedBody.contentType && !this.headers.has("content-type")) {
                this.headers.set("content-type", parsedBody.contentType);
            }
        }
    }
    Object.defineProperty(Response.prototype, "body", {
        enumerable: true,
        configurable: true,
        get: function() {
            if (this._bodyStream) return this._bodyStream;
            if (this._bodyBytes && this._bodyBytes.length > 0) {
                this._bodyStream = __vaMakeLazyBodyStream(this._bodyBytes);
                return this._bodyStream;
            }
            return null;
        }
    });
    Response.prototype._readBodyBytes = function() {
        if (this._bodyStream) {
            if (this.bodyUsed) return Promise.reject(new TypeError("Response body is already used"));
            this.bodyUsed = true;
            return __vaDrainReadableStream(this._bodyStream);
        }
        this.bodyUsed = true;
        return Promise.resolve(this._bodyBytes ? new Uint8Array(this._bodyBytes) : new Uint8Array(0));
    };
    Response.prototype.text = function() {
        return this._readBodyBytes().then(function(bytes) { return __vaUTF8Decode(bytes); });
    };
    Response.prototype.json = function() {
        return this.text().then(function(t) { return JSON.parse(t); });
    };
    Response.prototype.arrayBuffer = function() {
        return this._readBodyBytes().then(function(bytes) { return bytes.slice().buffer; });
    };
    Response.prototype.bytes = function() {
        return this._readBodyBytes();
    };
    Response.prototype.blob = function() {
        var ctype = this.headers.get("content-type") || "";
        return this._readBodyBytes().then(function(bytes) { return new Blob([bytes], { type: ctype }); });
    };
    Response.prototype.formData = function() {
        var ctype = this.headers.get("content-type") || "";
        return this.text().then(function(txt) {
            var fd = new FormData();
            if (ctype.indexOf("application/x-www-form-urlencoded") >= 0) {
                var usp = new URLSearchParams(txt);
                usp.forEach(function(v, k) { fd.append(k, v); });
            }
            return fd;
        });
    };
    Response.prototype.clone = function() {
        if (this.bodyUsed) throw new TypeError("Response body is already used");
        var clonedBody = null;
        if (this._bodyStream) {
            if (typeof this._bodyStream.tee === "function") {
                var branches = this._bodyStream.tee();
                this._bodyStream = branches[0];
                clonedBody = branches[1];
            } else {
                clonedBody = this._bodyStream;
            }
        } else if (this._bodyBytes) {
            clonedBody = new Uint8Array(this._bodyBytes);
        }
        return new Response(clonedBody, {
            status: this.status,
            statusText: this.statusText,
            headers: this.headers,
            url: this.url,
            redirected: this.redirected
        });
    };
    Response.json = function(data, init) {
        init = init || {};
        var headers = new Headers(init.headers);
        if (!headers.has("content-type")) headers.set("content-type", "application/json");
        return new Response(JSON.stringify(data), {
            status: init.status !== undefined ? init.status : 200,
            statusText: init.statusText || "",
            headers: headers
        });
    };
    Response.redirect = function(url, status) {
        return new Response(null, {
            status: status || 302,
            headers: { location: String(url) }
        });
    };

    function __vaMakeFetchResponse(status, statusText, headerPairs, bytes, url, redirected) {
        return new Response(bytes, {
            status: status,
            statusText: statusText,
            headers: headerPairs,
            url: url,
            redirected: redirected
        });
    }

    function fetch(input, init) {
        var req = (input instanceof Request) ? new Request(input, init) : new Request(input, init);
        if (req.signal && req.signal.aborted) {
            return Promise.reject(req.signal.reason || new DOMException("The operation was aborted.", "AbortError"));
        }
        if (!req._bodyStream || req._bodyBytes) {
            return new Promise(function(resolve, reject) {
                var wrappedResolve = __vaAlsWrapCallback(resolve);
                var wrappedReject = __vaAlsWrapCallback(reject);
                var fetchId = __vaStartFetch(
                    req.url,
                    req.method,
                    req.headers._toPairs(),
                    req._bodyBytes,
                    req.redirect || "follow",
                    wrappedResolve,
                    wrappedReject
                );
                if (fetchId >= 0 && req.signal && typeof req.signal.addEventListener === "function") {
                    req.signal.addEventListener("abort", function() {
                        var msg = (req.signal.reason && req.signal.reason.message) ? req.signal.reason.message : "The operation was aborted.";
                        __vaAbortFetch(fetchId, msg);
                    });
                }
            });
        }
        return req._readBodyBytes().then(function(bodyBytes) {
            if (req.signal && req.signal.aborted) {
                return Promise.reject(req.signal.reason || new DOMException("The operation was aborted.", "AbortError"));
            }
            return new Promise(function(resolve, reject) {
                var wrappedResolve = __vaAlsWrapCallback(resolve);
                var wrappedReject = __vaAlsWrapCallback(reject);
                var fetchId = __vaStartFetch(
                    req.url,
                    req.method,
                    req.headers._toPairs(),
                    bodyBytes,
                    req.redirect || "follow",
                    wrappedResolve,
                    wrappedReject
                );
                if (fetchId >= 0 && req.signal && typeof req.signal.addEventListener === "function") {
                    req.signal.addEventListener("abort", function() {
                        var msg = (req.signal.reason && req.signal.reason.message) ? req.signal.reason.message : "The operation was aborted.";
                        __vaAbortFetch(fetchId, msg);
                    });
                }
            });
        });
    }

    function structuredClone(value) {
        var seen = new WeakMap();
        function cloneInner(v) {
            if (v === null || typeof v !== "object") return v;
            if (seen.has(v)) return seen.get(v);
            if (v instanceof Date) return new Date(v.getTime());
            if (v instanceof RegExp) return new RegExp(v.source, v.flags);
            if (v instanceof ArrayBuffer) return v.slice(0);
            if (ArrayBuffer.isView(v)) return new v.constructor(v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength));
            if (Array.isArray(v)) {
                var arr = new Array(v.length);
                seen.set(v, arr);
                for (var i = 0; i < v.length; i++) arr[i] = cloneInner(v[i]);
                return arr;
            }
            if (v instanceof Map) {
                var map = new Map();
                seen.set(v, map);
                v.forEach(function(val, key) { map.set(cloneInner(key), cloneInner(val)); });
                return map;
            }
            if (v instanceof Set) {
                var set = new Set();
                seen.set(v, set);
                v.forEach(function(val) { set.add(cloneInner(val)); });
                return set;
            }
            var obj = {};
            seen.set(v, obj);
            var keys = Object.keys(v);
            for (var k = 0; k < keys.length; k++) {
                obj[keys[k]] = cloneInner(v[keys[k]]);
            }
            return obj;
        }
        return cloneInner(value);
    }

    var __vaWebGlobals = {
        atob: atob,
        btoa: btoa,
        TextEncoder: TextEncoder,
        TextDecoder: TextDecoder,
        DOMException: DOMException,
        AbortSignal: AbortSignal,
        AbortController: AbortController,
        URLSearchParams: URLSearchParams,
        URL: URL,
        Headers: Headers,
        Blob: Blob,
        File: File,
        FormData: FormData,
        Request: Request,
        Response: Response,
        fetch: fetch,
        structuredClone: structuredClone,
        __vaMakeFetchResponse: __vaMakeFetchResponse
    };
    var __vaGlobalNames = Object.keys(__vaWebGlobals);
    for (var __gi = 0; __gi < __vaGlobalNames.length; __gi++) {
        var __gk = __vaGlobalNames[__gi];
        Object.defineProperty(globalThis, __gk, {
            value: __vaWebGlobals[__gk],
            writable: true,
            enumerable: false,
            configurable: true
        });
    }
    })();
    """
}

// MARK: - Redirect Validation Delegate for Fetch

private final class FetchRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let mode: String
    private let lock = NSLock()
    private var _rejectedError: String?
    private var _didRedirect = false

    init(mode: String) {
        self.mode = mode
    }

    var rejectedError: String? {
        lock.withLock { _rejectedError }
    }

    var didRedirect: Bool {
        lock.withLock { _didRedirect }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if mode == "manual" {
            completionHandler(nil)
            return
        }
        if mode == "error" {
            lock.withLock { _rejectedError = "Redirect blocked by redirect: 'error' mode" }
            completionHandler(nil)
            return
        }
        guard let newURL = request.url else {
            lock.withLock { _rejectedError = "Invalid redirect URL" }
            completionHandler(nil)
            return
        }
        if let err = JSEventLoop.validateFetchURL(newURL) {
            lock.withLock { _rejectedError = err }
            completionHandler(nil)
            return
        }

        lock.withLock { _didRedirect = true }

        var sanitized = request
        if !FetchURLSecurityPolicy.isSameOrigin(task.originalRequest?.url, newURL)
            || !FetchURLSecurityPolicy.isSameOrigin(task.currentRequest?.url, newURL)
        {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }
}

/// Shared SSRF, loopback, and HTTP redirect validation policy for `JSEventLoop.fetch`
/// and `DevServerCoordinator` reverse-proxy forwarding.
public enum FetchURLSecurityPolicy: Sendable {
    /// Returns `true` when `rawHost` is an IP literal in a blocked private, CGNAT,
    /// link-local/metadata, unspecified, unique-local, or multicast range (or IPv4-mapped/compatible
    /// IPv6 form thereof). Explicit loopback (`127.0.0.0/8`, `::1`, `localhost`) is permitted.
    public static func isBlockedPrivateOrMetadataHost(_ rawHost: String) -> Bool {
        let host = normalizeHostLiteral(rawHost)

        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 || inet_aton(host, &addr4) == 1 {
            return isBlockedIPv4(UInt32(bigEndian: addr4.s_addr))
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return withUnsafeBytes(of: addr6) { raw -> Bool in
                let b = Array(raw.bindMemory(to: UInt8.self))
                guard b.count == 16 else { return true }
                // Allow IPv6 loopback ::1
                if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 {
                    return false
                }
                // Block unspecified ::
                if b.allSatisfy({ $0 == 0 }) {
                    return true
                }
                // IPv4-mapped IPv6 ::ffff:0:0/96 or IPv4-compatible ::/96
                if let mappedV4 = extractIPv4FromIPv6Bytes(b) {
                    return isBlockedIPv4(mappedV4)
                }
                // Unique local fc00::/7
                if (b[0] & 0xFE) == 0xFC {
                    return true
                }
                // Link-local fe80::/10
                if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 {
                    return true
                }
                // Multicast ff00::/8
                if b[0] == 0xFF {
                    return true
                }
                return false
            }
        }
        return false
    }

    /// Blocks `169.254.0.0/16`, `0.0.0.0/8`, and `::` (including IPv4-mapped/compatible forms)
    /// on initial proxy target URLs while allowing explicit loopback and private LAN dev targets.
    public static func isBlockedInitialProxyHost(_ rawHost: String) -> Bool {
        let host = normalizeHostLiteral(rawHost)

        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 || inet_aton(host, &addr4) == 1 {
            return isLinkLocalOrUnspecifiedIPv4(UInt32(bigEndian: addr4.s_addr))
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return withUnsafeBytes(of: addr6) { raw -> Bool in
                let b = Array(raw.bindMemory(to: UInt8.self))
                guard b.count == 16 else { return true }
                // Allow IPv6 loopback ::1
                if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 {
                    return false
                }
                // Block unspecified ::
                if b.allSatisfy({ $0 == 0 }) {
                    return true
                }
                if let mappedV4 = extractIPv4FromIPv6Bytes(b) {
                    return isLinkLocalOrUnspecifiedIPv4(mappedV4)
                }
                return false
            }
        }
        return false
    }

    /// Returns `true` for `localhost`, `*.localhost`, `127.0.0.0/8`, `::1`,
    /// or IPv4-mapped/compatible loopback literals (`::ffff:127.x.x.x`).
    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = normalizeHostLiteral(rawHost).lowercased()
        if host == "localhost" || host.hasSuffix(".localhost") {
            return true
        }

        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 || inet_aton(host, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            return (ip & 0xFF00_0000) == 0x7F00_0000
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return withUnsafeBytes(of: addr6) { raw -> Bool in
                let b = Array(raw.bindMemory(to: UInt8.self))
                guard b.count == 16 else { return false }
                if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 {
                    return true
                }
                if let mappedV4 = extractIPv4FromIPv6Bytes(b) {
                    return (mappedV4 & 0xFF00_0000) == 0x7F00_0000
                }
                return false
            }
        }
        return false
    }

    public static func isSameOrigin(_ lhs: URL?, _ rhs: URL) -> Bool {
        guard let lhs,
              let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              lhsScheme == rhsScheme,
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased(),
              lhsHost == rhsHost
        else { return false }
        return effectivePort(for: lhs, scheme: lhsScheme) == effectivePort(for: rhs, scheme: rhsScheme)
    }

    /// Validates an HTTP redirect for the dev-server reverse proxy.
    ///
    /// Rejects non-HTTP(S), private/CGNAT/link-local/metadata/unspecified/multicast/IPv4-mapped
    /// targets, and cross-origin redirects to loopback when `initialURL` was not loopback.
    /// Strips `Authorization` on cross-origin redirects.
    public static func validateProxyRedirect(
        initialURL: URL?,
        currentURL: URL?,
        redirectRequest: URLRequest
    ) -> URLRequest? {
        guard let newURL = redirectRequest.url,
              let scheme = newURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = newURL.host,
              !host.isEmpty
        else {
            return nil
        }

        if isBlockedPrivateOrMetadataHost(host) {
            return nil
        }

        let initialIsLoopback = initialURL?.host.map(isLoopbackHost) ?? false
        if isLoopbackHost(host), !initialIsLoopback, !isSameOrigin(initialURL, newURL) {
            return nil
        }

        var sanitized = redirectRequest
        if !isSameOrigin(initialURL, newURL) || !isSameOrigin(currentURL, newURL) {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return sanitized
    }

    private static func normalizeHostLiteral(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") { host.removeLast() }
        if let zoneIdx = host.firstIndex(of: "%") {
            host = String(host[..<zoneIdx])
        }
        return host
    }

    private static func extractIPv4FromIPv6Bytes(_ b: [UInt8]) -> UInt32? {
        let isV4Mapped = b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF
        let isV4Compat = b[0..<12].allSatisfy({ $0 == 0 })
        guard isV4Mapped || isV4Compat else { return nil }
        return (UInt32(b[12]) << 24) | (UInt32(b[13]) << 16) | (UInt32(b[14]) << 8) | UInt32(b[15])
    }

    private static func isBlockedIPv4(_ ip: UInt32) -> Bool {
        // Loopback 127.0.0.0/8 is explicitly permitted here and gated per-context via isLoopbackHost.
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return false }
        if isLinkLocalOrUnspecifiedIPv4(ip) { return true }
        // Private 10.0.0.0/8
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
        // CGNAT 100.64.0.0/10
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return true }
        // Private 172.16.0.0/12
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
        // Private 192.168.0.0/16
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        // Multicast & reserved 224.0.0.0/4
        if (ip & 0xF000_0000) >= 0xE000_0000 { return true }
        return false
    }

    private static func isLinkLocalOrUnspecifiedIPv4(_ ip: UInt32) -> Bool {
        // Unspecified 0.0.0.0/8
        if (ip & 0xFF00_0000) == 0x0000_0000 { return true }
        // Link-local / cloud metadata 169.254.0.0/16
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return true }
        return false
    }

    private static func effectivePort(for url: URL, scheme: String) -> Int? {
        if let port = url.port { return port }
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

private extension NSCondition {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
