import Foundation
import JavaScriptCore

extension NodeBuiltins {
    static func installWorkerThreadsBindings(on context: JSContext, session: JSSession) {
        let getPool: (JSSession) -> WorkerThreadPool = { liveSession in
            if let existing = liveSession.workerPool {
                return existing
            }
            let created = WorkerThreadPool(parentSession: liveSession)
            liveSession.workerPool = created
            return created
        }

        let spawnWorker: @convention(block) (Int, String, Bool, Bool, JSValue, JSValue, JSValue) -> Any = {
            [weak session] workerID, target, isEval, isFork, argsVal, workerDataVal, envVal in
            guard let session else { return "Session closed" }
            let args = (argsVal.toArray() ?? []).map { String(describing: $0) }
            let workerDataJSON: String? = (workerDataVal.isString) ? workerDataVal.toString() : nil
            var envOverrides: [String: String]?
            if envVal.isObject && !envVal.isNull && !envVal.isUndefined,
               let dict = envVal.toDictionary()
            {
                var mapped: [String: String] = [:]
                for (k, v) in dict {
                    mapped[String(describing: k)] = String(describing: v)
                }
                envOverrides = mapped
            }

            let pool = getPool(session)
            if let err = pool.spawnWorker(
                workerID: workerID,
                scriptOrPath: target,
                isEval: isEval,
                isFork: isFork,
                args: args,
                workerDataJSON: workerDataJSON,
                envOverrides: envOverrides
            ) {
                return err
            }
            return NSNull()
        }

        let postToWorker: @convention(block) (Int, String) -> Void = { [weak session] workerID, payloadJSON in
            session?.workerPool?.postMessage(workerID: workerID, payloadJSON: payloadJSON)
        }

        let terminateWorker: @convention(block) (Int) -> Void = { [weak session] workerID in
            session?.workerPool?.terminate(workerID: workerID)
        }

        let setWorkerRef: @convention(block) (Int, Bool) -> Void = { [weak session] workerID, isRef in
            session?.workerPool?.setRef(workerID: workerID, isRef: isRef)
        }

        let postToParent: @convention(block) (String) -> Void = { [weak session] payloadJSON in
            session?.workerPortSendHandler?(payloadJSON)
        }

        let setParentPortRef: @convention(block) (Bool) -> Void = { [weak session] active in
            guard let session else { return }
            if active {
                session.eventLoop.incrementPendingAsync()
            } else {
                session.eventLoop.decrementPendingAsync()
            }
        }

        context.setObject(session.isMainThread, forKeyedSubscript: "__vaIsMainThread" as NSString)
        context.setObject(session.threadId, forKeyedSubscript: "__vaThreadId" as NSString)
        context.setObject(session.workerDataJSON ?? NSNull() as Any, forKeyedSubscript: "__vaWorkerDataJSON" as NSString)
        context.setObject(spawnWorker, forKeyedSubscript: "__vaWorkerSpawn" as NSString)
        context.setObject(postToWorker, forKeyedSubscript: "__vaWorkerPostToChild" as NSString)
        context.setObject(terminateWorker, forKeyedSubscript: "__vaWorkerTerminate" as NSString)
        context.setObject(setWorkerRef, forKeyedSubscript: "__vaWorkerSetRef" as NSString)
        context.setObject(postToParent, forKeyedSubscript: "__vaWorkerPostToParent" as NSString)
        context.setObject(setParentPortRef, forKeyedSubscript: "__vaWorkerSetParentPortRef" as NSString)

        _ = context.evaluateScript(workerThreadsJS)
    }

    private static let workerThreadsJS = """
    var __vaWorkerThreadsModule = (function() {
        var workersById = Object.create(null);
        var nextWorkerId = 1;

        function encodePayload(val) {
            if (val === undefined) return JSON.stringify({ __vaUndef: true });
            return JSON.stringify({
                v: val
            }, function(_k, v) {
                if (v instanceof Uint8Array) {
                    return { __vaBytes: Array.prototype.slice.call(v) };
                }
                return v;
            });
        }

        function decodePayload(json) {
            if (typeof json !== "string" || json.length === 0) return undefined;
            var parsed = JSON.parse(json, function(_k, v) {
                if (v && typeof v === "object" && Array.isArray(v.__vaBytes)) {
                    return Buffer.from(v.__vaBytes);
                }
                if (v && typeof v === "object" && v.type === "Buffer" && Array.isArray(v.data)) {
                    return Buffer.from(v.data);
                }
                return v;
            });
            if (parsed && parsed.__vaUndef) return undefined;
            return parsed ? parsed.v : undefined;
        }

        // ---- MessagePort & MessageChannel ----
        function MessagePort() {
            EventEmitter.call(this);
            this._peer = null;
            this._queue = [];
            this._started = false;
            this._closed = false;
        }
        MessagePort.prototype = Object.create(EventEmitter.prototype);
        MessagePort.prototype.constructor = MessagePort;

        MessagePort.prototype._deliver = function(msg) {
            if (this._closed) return;
            var hasListeners = this.listenerCount("message") > 0 || typeof this.onmessage === "function";
            if (this._started || hasListeners) {
                var cloned = structuredClone(msg);
                this.emit("message", cloned);
                if (typeof this.onmessage === "function") {
                    this.onmessage({ data: cloned });
                }
            } else {
                this._queue.push(structuredClone(msg));
            }
        };

        MessagePort.prototype.postMessage = function(value) {
            if (this._closed) return;
            var peer = this._peer;
            if (!peer || peer._closed) return;
            var cloned = structuredClone(value);
            queueMicrotask(function() {
                peer._deliver(cloned);
            });
        };

        MessagePort.prototype.start = function() {
            this._started = true;
            while (this._queue.length > 0 && !this._closed) {
                var msg = this._queue.shift();
                this.emit("message", msg);
                if (typeof this.onmessage === "function") {
                    this.onmessage({ data: msg });
                }
            }
        };

        MessagePort.prototype.on = function(event, listener) {
            var res = EventEmitter.prototype.on.call(this, event, listener);
            if (event === "message") {
                this.start();
            }
            return res;
        };
        MessagePort.prototype.addListener = MessagePort.prototype.on;

        MessagePort.prototype.close = function(cb) {
            if (this._closed) return;
            this._closed = true;
            this._queue = [];
            if (typeof cb === "function") this.once("close", cb);
            this.emit("close");
        };

        MessagePort.prototype.ref = function() { return this; };
        MessagePort.prototype.unref = function() { return this; };

        function MessageChannel() {
            this.port1 = new MessagePort();
            this.port2 = new MessagePort();
            this.port1._peer = this.port2;
            this.port2._peer = this.port1;
        }

        function receiveMessageOnPort(port) {
            if (!port || !Array.isArray(port._queue) || port._queue.length === 0) {
                return undefined;
            }
            return { message: port._queue.shift() };
        }

        // ---- parentPort (when inside worker thread) ----
        var parentPort = null;
        if (!__vaIsMainThread) {
            parentPort = new EventEmitter();
            parentPort._closed = false;
            parentPort._refCounted = false;
            parentPort._syncRef = function() {
                var wantsRef = !parentPort._closed && parentPort.listenerCount("message") > 0 && !parentPort._unreffed;
                if (wantsRef && !parentPort._refCounted) {
                    parentPort._refCounted = true;
                    __vaWorkerSetParentPortRef(true);
                } else if (!wantsRef && parentPort._refCounted) {
                    parentPort._refCounted = false;
                    __vaWorkerSetParentPortRef(false);
                }
            };
            var origOn = parentPort.on.bind(parentPort);
            parentPort.on = function(ev, fn) {
                var r = origOn(ev, fn);
                parentPort._syncRef();
                return r;
            };
            parentPort.addListener = parentPort.on;
            var origOff = parentPort.off.bind(parentPort);
            parentPort.off = function(ev, fn) {
                var r = origOff(ev, fn);
                parentPort._syncRef();
                return r;
            };
            parentPort.removeListener = parentPort.off;
            parentPort.postMessage = function(value) {
                if (parentPort._closed) return;
                __vaWorkerPostToParent(encodePayload(value));
            };
            parentPort.close = function() {
                if (parentPort._closed) return;
                parentPort._closed = true;
                parentPort._syncRef();
                parentPort.emit("close");
            };
            parentPort.start = function() {};
            parentPort.ref = function() {
                parentPort._unreffed = false;
                parentPort._syncRef();
                return parentPort;
            };
            parentPort.unref = function() {
                parentPort._unreffed = true;
                parentPort._syncRef();
                return parentPort;
            };

            globalThis.__vaOnWorkerParentPortMessage = function(payloadJSON) {
                if (!parentPort || parentPort._closed) return;
                var msg = decodePayload(payloadJSON);
                parentPort.emit("message", msg);
            };
        }

        // ---- Worker callbacks from Swift ----
        globalThis.__vaOnWorkerOnline = function(workerId, threadId) {
            var w = workersById[workerId];
            if (!w) return;
            w.threadId = threadId;
            w.emit("online");
        };

        globalThis.__vaOnWorkerMessageFromChild = function(workerId, payloadJSON) {
            var w = workersById[workerId];
            if (!w) return;
            var msg = decodePayload(payloadJSON);
            w.emit("message", msg);
        };

        globalThis.__vaOnWorkerError = function(workerId, message) {
            var w = workersById[workerId];
            if (!w) return;
            var err = new Error(message);
            if (w.listenerCount("error") > 0) {
                w.emit("error", err);
            }
        };

        globalThis.__vaOnWorkerExit = function(workerId, code) {
            var w = workersById[workerId];
            if (!w) return;
            w._exited = true;
            w._exitCode = code;
            delete workersById[workerId];
            w.emit("exit", code);
            if (w._terminateResolvers) {
                while (w._terminateResolvers.length > 0) {
                    w._terminateResolvers.shift()(code);
                }
            }
        };

        // ---- Worker ----
        function Worker(filename, options) {
            EventEmitter.call(this);
            options = options || {};
            this._workerId = nextWorkerId++;
            this.threadId = -1;
            this._exited = false;
            this._exitCode = 0;
            this._terminateResolvers = [];

            var target = filename instanceof URL ? __vaURLModule.fileURLToPath(filename) : String(filename);
            var isEval = Boolean(options.eval);
            var isFork = Boolean(options._isFork);
            var argv = Array.isArray(options.argv) ? options.argv.map(String) : [];
            var workerDataJSON = options.workerData !== undefined ? encodePayload(options.workerData) : null;
            var envOverrides = (options.env && options.env !== SHARE_ENV && typeof options.env === "object") ? options.env : null;

            workersById[this._workerId] = this;
            var errMsg = __vaWorkerSpawn(
                this._workerId,
                target,
                isEval,
                isFork,
                argv,
                workerDataJSON,
                envOverrides
            );
            if (typeof errMsg === "string" && errMsg.length > 0) {
                delete workersById[this._workerId];
                var err = new Error(errMsg);
                if (errMsg.indexOf("ERR_WORKER_MAX_CONCURRENCY") >= 0) err.code = "ERR_WORKER_MAX_CONCURRENCY";
                else if (errMsg.indexOf("EAGAIN") >= 0) err.code = "EAGAIN";
                throw err;
            }
        }
        Worker.prototype = Object.create(EventEmitter.prototype);
        Worker.prototype.constructor = Worker;
        Worker.prototype.postMessage = function(value) {
            if (this._exited) return;
            __vaWorkerPostToChild(this._workerId, encodePayload(value));
        };
        Worker.prototype.terminate = function() {
            var self = this;
            if (this._exited) return Promise.resolve(this._exitCode);
            return new Promise(function(resolve) {
                self._terminateResolvers.push(resolve);
                __vaWorkerTerminate(self._workerId);
            });
        };
        Worker.prototype.ref = function() {
            __vaWorkerSetRef(this._workerId, true);
            return this;
        };
        Worker.prototype.unref = function() {
            __vaWorkerSetRef(this._workerId, false);
            return this;
        };

        var SHARE_ENV = Symbol.for("nodejs.worker_threads.SHARE_ENV");
        var decodedWorkerData = __vaWorkerDataJSON ? decodePayload(__vaWorkerDataJSON) : null;

        var mod = {
            isMainThread: Boolean(__vaIsMainThread),
            threadId: Number(__vaThreadId) || 0,
            workerData: decodedWorkerData,
            parentPort: parentPort,
            SHARE_ENV: SHARE_ENV,
            resourceLimits: {},
            MessageChannel: MessageChannel,
            MessagePort: MessagePort,
            receiveMessageOnPort: receiveMessageOnPort,
            Worker: Worker,
            markAsUntransferable: function() {},
            moveMessagePortToContext: function(port) { return port; },
            getEnvironmentData: function() { return undefined; },
            setEnvironmentData: function() {}
        };
        mod.default = mod;
        return mod;
    })();
    """
}
