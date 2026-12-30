import Foundation
import JavaScriptCore

extension NodeBuiltins {
    static func installMiscBindings(on context: JSContext, session: JSSession) {
        let dnsLookupCheck: @convention(block) (String) -> Any = { hostname in
            let trimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return ["error": "ENOTFOUND", "message": "getaddrinfo ENOTFOUND \(hostname)"]
            }
            if FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(trimmed) {
                return [
                    "error": "EACCES",
                    "message": "dns lookup blocked: private, link-local, or metadata host '\(hostname)'",
                ]
            }
            if FetchURLSecurityPolicy.isLoopbackHost(trimmed) {
                let isV6 = trimmed == "::1" || trimmed == "[::1]"
                return ["address": isV6 ? "::1" : "127.0.0.1", "family": isV6 ? 6 : 4]
            }
            let ipVer = Self.detectIPVersion(trimmed)
            if ipVer == 4 || ipVer == 6 {
                return ["address": trimmed, "family": ipVer]
            }
            // Perform safe DNS lookup and filter any private/metadata addresses
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var res: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(trimmed, nil, &hints, &res)
            guard rc == 0, let head = res else {
                return ["error": "ENOTFOUND", "message": "getaddrinfo ENOTFOUND \(hostname)"]
            }
            defer { freeaddrinfo(head) }

            var results: [[String: Any]] = []
            var ptr: UnsafeMutablePointer<addrinfo>? = head
            while let cur = ptr {
                if let sa = cur.pointee.ai_addr {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let nameRC = getnameinfo(
                        sa,
                        cur.pointee.ai_addrlen,
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if nameRC == 0 {
                        let ip = hostBuf.withUnsafeBufferPointer { buf -> String in
                            guard let base = buf.baseAddress else { return "" }
                            return String(cString: base)
                        }
                        if !ip.isEmpty && !FetchURLSecurityPolicy.isBlockedPrivateOrMetadataHost(ip) {
                            let fam = cur.pointee.ai_family == AF_INET6 ? 6 : 4
                            results.append(["address": ip, "family": fam])
                        }
                    }
                }
                ptr = cur.pointee.ai_next
            }

            if let first = results.first {
                return ["address": first["address"] ?? "", "family": first["family"] ?? 4, "all": results]
            }
            return ["error": "ENOTFOUND", "message": "getaddrinfo ENOTFOUND \(hostname)"]
        }

        let heapMemoryBytes: @convention(block) () -> Double = {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
            let kr: kern_return_t = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            if kr == KERN_SUCCESS {
                return Double(info.resident_size)
            }
            return 32 * 1024 * 1024
        }

        let vmEvalInThisContext: @convention(block) (String, String) -> JSValue = { [weak context] code, filename in
            guard let ctx = context else {
                return JSValue(undefinedIn: JSContext.current())
            }
            // Swap exceptionHandler locally so caught VM exceptions (e.g. `try { vm.runInThisContext("{{{") } catch {}`)
            // do not poison `session.lastError`, while still propagating into JS `try/catch`.
            let prevHandler = ctx.exceptionHandler
            var capturedException: JSValue?
            ctx.exceptionHandler = { _, exc in
                capturedException = exc
            }
            defer { ctx.exceptionHandler = prevHandler }

            let result: JSValue?
            if !filename.isEmpty {
                let sourceURL: URL
                if filename.hasPrefix("file://"), let parsed = URL(string: filename) {
                    sourceURL = parsed
                } else {
                    sourceURL = URL(fileURLWithPath: filename)
                }
                result = ctx.evaluateScript(code, withSourceURL: sourceURL)
            } else {
                result = ctx.evaluateScript(code)
            }
            if let capturedException {
                ctx.exception = capturedException
                return JSValue(undefinedIn: ctx)
            }
            return result ?? JSValue(undefinedIn: ctx)
        }

        let vmCheckSyntax: @convention(block) (String, String) -> Bool = { [weak context] code, filename in
            guard let ctx = context, let globalCtx = ctx.jsGlobalContextRef else {
                return true
            }
            let utf16Code = Array(code.utf16)
            let scriptStr = utf16Code.withUnsafeBufferPointer { buf in
                JSStringCreateWithCharacters(buf.baseAddress, buf.count)
            }
            defer { if let scriptStr { JSStringRelease(scriptStr) } }
            let utf16File = Array(filename.utf16)
            let urlStr: JSStringRef? = filename.isEmpty ? nil : utf16File.withUnsafeBufferPointer { buf in
                JSStringCreateWithCharacters(buf.baseAddress, buf.count)
            }
            defer { if let urlStr { JSStringRelease(urlStr) } }
            var exceptionRef: JSValueRef?
            let ok = JSCheckScriptSyntax(globalCtx, scriptStr, urlStr, 1, &exceptionRef)
            if !ok, let exceptionRef {
                ctx.exception = JSValue(jsValueRef: exceptionRef, in: ctx)
                return false
            }
            return ok
        }

        context.setObject(dnsLookupCheck, forKeyedSubscript: "__vaDNSLookup" as NSString)
        context.setObject(heapMemoryBytes, forKeyedSubscript: "__vaHeapBytes" as NSString)
        context.setObject(vmEvalInThisContext, forKeyedSubscript: "__vaVMEvalInThisContext" as NSString)
        context.setObject(vmCheckSyntax, forKeyedSubscript: "__vaVMCheckSyntax" as NSString)
        _ = session
        _ = context.evaluateScript(miscBuiltinsJS)
    }

    private static let miscBuiltinsJS = """
    // ---- node:timers & node:timers/promises ----
    var __vaTimersModule = {
        setTimeout: setTimeout,
        clearTimeout: clearTimeout,
        setInterval: setInterval,
        clearInterval: clearInterval,
        setImmediate: setImmediate,
        clearImmediate: clearImmediate
    };
    __vaTimersModule.default = __vaTimersModule;

    var __vaTimersPromisesModule = (function() {
        function pSetTimeout(delay, value, options) {
            delay = Number(delay) || 0;
            var signal = options && options.signal;
            if (signal && signal.aborted) {
                return Promise.reject(signal.reason || new DOMException("The operation was aborted", "AbortError"));
            }
            return new Promise(function(resolve, reject) {
                var id = setTimeout(function() {
                    resolve(value);
                }, delay);
                if (signal && typeof signal.addEventListener === "function") {
                    signal.addEventListener("abort", function() {
                        clearTimeout(id);
                        reject(signal.reason || new DOMException("The operation was aborted", "AbortError"));
                    });
                }
            });
        }

        function pSetImmediate(value, options) {
            var signal = options && options.signal;
            if (signal && signal.aborted) {
                return Promise.reject(signal.reason || new DOMException("The operation was aborted", "AbortError"));
            }
            return new Promise(function(resolve, reject) {
                var id = setImmediate(function() {
                    resolve(value);
                });
                if (signal && typeof signal.addEventListener === "function") {
                    signal.addEventListener("abort", function() {
                        clearImmediate(id);
                        reject(signal.reason || new DOMException("The operation was aborted", "AbortError"));
                    });
                }
            });
        }

        function pSetInterval(delay, value, options) {
            delay = Number(delay) || 0;
            var signal = options && options.signal;
            var closed = Boolean(signal && signal.aborted);
            var queue = 0;
            var waiters = [];
            var timerId = null;

            function stopAll() {
                if (closed) return;
                closed = true;
                if (timerId !== null) {
                    clearInterval(timerId);
                    timerId = null;
                }
                while (waiters.length > 0) {
                    var w = waiters.shift();
                    if (signal && signal.aborted) {
                        w.reject(signal.reason || new DOMException("The operation was aborted", "AbortError"));
                    } else {
                        w.resolve({ value: undefined, done: true });
                    }
                }
            }

            if (signal && typeof signal.addEventListener === "function") {
                signal.addEventListener("abort", stopAll);
            }

            if (!closed) {
                timerId = setInterval(function() {
                    if (closed) return;
                    if (waiters.length > 0) {
                        waiters.shift().resolve({ value: value, done: false });
                    } else {
                        queue++;
                    }
                }, delay);
            }

            return {
                next: function() {
                    if (signal && signal.aborted) {
                        return Promise.reject(signal.reason || new DOMException("The operation was aborted", "AbortError"));
                    }
                    if (closed) {
                        return Promise.resolve({ value: undefined, done: true });
                    }
                    if (queue > 0) {
                        queue--;
                        return Promise.resolve({ value: value, done: false });
                    }
                    return new Promise(function(resolve, reject) {
                        waiters.push({ resolve: resolve, reject: reject });
                    });
                },
                return: function() {
                    stopAll();
                    return Promise.resolve({ value: undefined, done: true });
                },
                [Symbol.asyncIterator]: function() { return this; }
            };
        }

        var mod = {
            setTimeout: pSetTimeout,
            setImmediate: pSetImmediate,
            setInterval: pSetInterval,
            scheduler: {
                wait: function(delay, options) { return pSetTimeout(delay, undefined, options); },
                yield: function() { return pSetImmediate(); }
            }
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:perf_hooks ----
    var __vaPerfHooksModule = (function() {
        var marks = [];
        var observers = [];

        function PerformanceEntry(name, entryType, startTime, duration) {
            this.name = name;
            this.entryType = entryType;
            this.startTime = startTime;
            this.duration = duration;
        }

        var perf = {
            now: function() { return __vaPerfNow(); },
            timeOrigin: performance.timeOrigin,
            mark: function(name, options) {
                var t = (options && typeof options.startTime === "number") ? options.startTime : __vaPerfNow();
                var entry = new PerformanceEntry(String(name), "mark", t, 0);
                marks.push(entry);
                notifyObservers([entry]);
                return entry;
            },
            measure: function(name, startMark, endMark) {
                var start = 0;
                var end = __vaPerfNow();
                if (typeof startMark === "string") {
                    for (var i = marks.length - 1; i >= 0; i--) {
                        if (marks[i].name === startMark) { start = marks[i].startTime; break; }
                    }
                }
                if (typeof endMark === "string") {
                    for (var j = marks.length - 1; j >= 0; j--) {
                        if (marks[j].name === endMark) { end = marks[j].startTime; break; }
                    }
                }
                var entry = new PerformanceEntry(String(name), "measure", start, Math.max(0, end - start));
                notifyObservers([entry]);
                return entry;
            },
            getEntries: function() { return marks.slice(); },
            getEntriesByName: function(name) { return marks.filter(function(e) { return e.name === name; }); },
            getEntriesByType: function(type) { return marks.filter(function(e) { return e.entryType === type; }); },
            clearMarks: function(name) {
                marks = name === undefined ? [] : marks.filter(function(e) { return e.name !== name; });
            },
            clearMeasures: function() {},
            timerify: function(fn) { return fn; }
        };

        function notifyObservers(entries) {
            if (observers.length === 0) return;
            var list = {
                getEntries: function() { return entries.slice(); },
                getEntriesByName: function(n) { return entries.filter(function(e) { return e.name === n; }); },
                getEntriesByType: function(t) { return entries.filter(function(e) { return e.entryType === t; }); }
            };
            for (var i = 0; i < observers.length; i++) {
                var obs = observers[i];
                var filtered = obs._types.length === 0 ? entries : entries.filter(function(e) {
                    return obs._types.indexOf(e.entryType) >= 0;
                });
                if (filtered.length > 0) {
                    obs._callback(list, obs);
                }
            }
        }

        function PerformanceObserver(callback) {
            if (typeof callback !== "function") throw new TypeError("PerformanceObserver callback must be a function");
            this._callback = callback;
            this._types = [];
        }
        PerformanceObserver.prototype.observe = function(options) {
            this._types = options && Array.isArray(options.entryTypes)
                ? options.entryTypes.slice()
                : (options && options.type ? [String(options.type)] : []);
            if (observers.indexOf(this) === -1) observers.push(this);
        };
        PerformanceObserver.prototype.disconnect = function() {
            observers = observers.filter(function(o) { return o !== this; }, this);
        };

        function monitorEventLoopDelay() {
            return {
                min: 0, max: 0, mean: 0, stddev: 0, exceeds: 0,
                enable: function() { return true; },
                disable: function() { return true; },
                reset: function() {},
                percentile: function() { return 0; }
            };
        }

        var mod = {
            performance: perf,
            PerformanceObserver: PerformanceObserver,
            PerformanceEntry: PerformanceEntry,
            monitorEventLoopDelay: monitorEventLoopDelay,
            constants: { NODE_PERFORMANCE_GC_MAJOR: 4, NODE_PERFORMANCE_GC_MINOR: 1 }
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:diagnostics_channel ----
    var __vaDiagnosticsChannelModule = (function() {
        var channels = Object.create(null);

        function Channel(name) {
            this.name = String(name);
            this._subscribers = [];
        }
        Object.defineProperty(Channel.prototype, "hasSubscribers", {
            get: function() { return this._subscribers.length > 0; }
        });
        Channel.prototype.subscribe = function(fn) {
            if (typeof fn === "function" && this._subscribers.indexOf(fn) === -1) {
                this._subscribers.push(fn);
            }
        };
        Channel.prototype.unsubscribe = function(fn) {
            var idx = this._subscribers.indexOf(fn);
            if (idx >= 0) {
                this._subscribers.splice(idx, 1);
                return true;
            }
            return false;
        };
        Channel.prototype.publish = function(message) {
            var subs = this._subscribers.slice();
            for (var i = 0; i < subs.length; i++) {
                subs[i](message, this.name);
            }
        };

        function channel(name) {
            var key = String(name);
            if (!channels[key]) channels[key] = new Channel(key);
            return channels[key];
        }

        function hasSubscribers(name) {
            var ch = channels[String(name)];
            return Boolean(ch && ch.hasSubscribers);
        }

        function subscribe(name, onMessage) {
            channel(name).subscribe(onMessage);
        }

        function unsubscribe(name, onMessage) {
            var ch = channels[String(name)];
            return ch ? ch.unsubscribe(onMessage) : false;
        }

        function tracingChannel(nameOrChannels) {
            var base = typeof nameOrChannels === "string" ? nameOrChannels : "tracing";
            return {
                start: channel("tracing:" + base + ":start"),
                end: channel("tracing:" + base + ":end"),
                asyncStart: channel("tracing:" + base + ":asyncStart"),
                asyncEnd: channel("tracing:" + base + ":asyncEnd"),
                error: channel("tracing:" + base + ":error"),
                subscribe: function(handlers) {
                    if (handlers.start) this.start.subscribe(handlers.start);
                    if (handlers.end) this.end.subscribe(handlers.end);
                    if (handlers.asyncStart) this.asyncStart.subscribe(handlers.asyncStart);
                    if (handlers.asyncEnd) this.asyncEnd.subscribe(handlers.asyncEnd);
                    if (handlers.error) this.error.subscribe(handlers.error);
                },
                unsubscribe: function(handlers) {
                    if (handlers.start) this.start.unsubscribe(handlers.start);
                    if (handlers.end) this.end.unsubscribe(handlers.end);
                    if (handlers.asyncStart) this.asyncStart.unsubscribe(handlers.asyncStart);
                    if (handlers.asyncEnd) this.asyncEnd.unsubscribe(handlers.asyncEnd);
                    if (handlers.error) this.error.unsubscribe(handlers.error);
                },
                traceSync: function(fn, context, thisArg) {
                    var args = Array.prototype.slice.call(arguments, 3);
                    context = context || {};
                    this.start.publish(context);
                    try {
                        var res = fn.apply(thisArg, args);
                        context.result = res;
                        this.end.publish(context);
                        return res;
                    } catch (err) {
                        context.error = err;
                        this.error.publish(context);
                        throw err;
                    }
                }
            };
        }

        var mod = {
            Channel: Channel,
            channel: channel,
            hasSubscribers: hasSubscribers,
            subscribe: subscribe,
            unsubscribe: unsubscribe,
            tracingChannel: tracingChannel
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:string_decoder ----
    var __vaStringDecoderModule = (function() {
        function StringDecoder(encoding) {
            this.encoding = String(encoding || "utf8").toLowerCase();
            if (this.encoding === "utf-8") this.encoding = "utf8";
            this._pending = Buffer.alloc(0);
        }
        StringDecoder.prototype.write = function(buf) {
            var input = Buffer.isBuffer(buf) ? buf : Buffer.from(buf);
            if (this.encoding !== "utf8") {
                return input.toString(this.encoding);
            }
            var combined = this._pending.length > 0 ? Buffer.concat([this._pending, input]) : input;
            var incomplete = 0;
            var len = combined.length;
            if (len > 0) {
                var i = len - 1;
                while (i >= 0 && i >= len - 4 && (combined[i] & 0xc0) === 0x80) i--;
                if (i >= 0 && (combined[i] & 0x80) !== 0) {
                    var b = combined[i];
                    var expected = (b & 0xe0) === 0xc0 ? 2 : ((b & 0xf0) === 0xe0 ? 3 : ((b & 0xf8) === 0xf0 ? 4 : 1));
                    if (len - i < expected) {
                        incomplete = len - i;
                    }
                }
            }
            if (incomplete > 0) {
                this._pending = combined.subarray(len - incomplete);
                return combined.subarray(0, len - incomplete).toString("utf8");
            }
            this._pending = Buffer.alloc(0);
            return combined.toString("utf8");
        };
        StringDecoder.prototype.end = function(buf) {
            var out = buf !== undefined ? this.write(buf) : "";
            if (this._pending.length > 0) {
                out += this._pending.toString(this.encoding);
                this._pending = Buffer.alloc(0);
            }
            return out;
        };
        var mod = { StringDecoder: StringDecoder };
        mod.default = mod;
        return mod;
    })();

    // ---- node:querystring ----
    var __vaQueryStringModule = (function() {
        function escapeStr(s) {
            return encodeURIComponent(String(s));
        }
        function unescapeStr(s) {
            return decodeURIComponent(String(s).replace(/\\+/g, " "));
        }
        function parse(str, sep, eq) {
            sep = sep || "&";
            eq = eq || "=";
            var out = Object.create(null);
            if (typeof str !== "string" || str.length === 0) return out;
            var parts = str.split(sep);
            for (var i = 0; i < parts.length; i++) {
                var p = parts[i];
                if (!p) continue;
                var idx = p.indexOf(eq);
                var k = unescapeStr(idx >= 0 ? p.slice(0, idx) : p);
                var v = idx >= 0 ? unescapeStr(p.slice(idx + eq.length)) : "";
                if (Object.prototype.hasOwnProperty.call(out, k)) {
                    if (Array.isArray(out[k])) out[k].push(v);
                    else out[k] = [out[k], v];
                } else {
                    out[k] = v;
                }
            }
            return out;
        }
        function stringify(obj, sep, eq) {
            sep = sep || "&";
            eq = eq || "=";
            if (!obj || typeof obj !== "object") return "";
            var pairs = [];
            var keys = Object.keys(obj);
            for (var i = 0; i < keys.length; i++) {
                var k = keys[i];
                var val = obj[k];
                var ek = escapeStr(k);
                if (Array.isArray(val)) {
                    for (var j = 0; j < val.length; j++) {
                        pairs.push(ek + eq + escapeStr(val[j]));
                    }
                } else if (val !== undefined) {
                    pairs.push(ek + eq + escapeStr(val));
                }
            }
            return pairs.join(sep);
        }
        var mod = {
            parse: parse,
            decode: parse,
            stringify: stringify,
            encode: stringify,
            escape: escapeStr,
            unescape: unescapeStr
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:tty ----
    var __vaTTYModule = (function() {
        function ReadStream() { __vaStreamModule.Readable.call(this); this.isTTY = false; }
        ReadStream.prototype = Object.create(__vaStreamModule.Readable.prototype);
        function WriteStream() { __vaStreamModule.Writable.call(this); this.isTTY = false; this.columns = 80; this.rows = 24; }
        WriteStream.prototype = Object.create(__vaStreamModule.Writable.prototype);
        WriteStream.prototype.hasColors = function() { return false; };
        var mod = {
            isatty: function() { return false; },
            ReadStream: ReadStream,
            WriteStream: WriteStream
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:readline & node:readline/promises ----
    var __vaReadlineModule = (function() {
        function Interface(options) {
            EventEmitter.call(this);
            options = options || {};
            this.input = options.input || null;
            this.output = options.output || null;
            this._closed = false;
            var self = this;
            if (this.input && typeof this.input.on === "function") {
                var buf = "";
                this.input.on("data", function(chunk) {
                    buf += String(chunk);
                    var lines = buf.split(/\\r?\\n/);
                    buf = lines.pop();
                    for (var i = 0; i < lines.length; i++) {
                        self.emit("line", lines[i]);
                    }
                });
                this.input.on("end", function() {
                    if (buf.length > 0) {
                        self.emit("line", buf);
                        buf = "";
                    }
                    self.close();
                });
            }
        }
        Interface.prototype = Object.create(EventEmitter.prototype);
        Interface.prototype.constructor = Interface;
        Interface.prototype.question = function(query, cb) {
            if (this.output && typeof this.output.write === "function") {
                this.output.write(String(query));
            }
            if (typeof cb === "function") {
                this.once("line", cb);
            }
        };
        Interface.prototype.prompt = function() {};
        Interface.prototype.setPrompt = function() {};
        Interface.prototype.write = function(data) {
            if (data !== undefined && data !== null) {
                var lines = String(data).split(/\\r?\\n/);
                for (var i = 0; i < lines.length; i++) {
                    if (lines[i].length > 0) this.emit("line", lines[i]);
                }
            }
        };
        Interface.prototype.close = function() {
            if (this._closed) return;
            this._closed = true;
            this.emit("close");
        };
        Interface.prototype[Symbol.asyncIterator] = function() {
            var self = this;
            var q = [];
            var waiters = [];
            var closed = this._closed;
            this.on("line", function(line) {
                if (waiters.length > 0) waiters.shift().resolve({ value: line, done: false });
                else q.push(line);
            });
            this.once("close", function() {
                closed = true;
                while (waiters.length > 0) waiters.shift().resolve({ value: undefined, done: true });
            });
            return {
                next: function() {
                    if (q.length > 0) return Promise.resolve({ value: q.shift(), done: false });
                    if (closed) return Promise.resolve({ value: undefined, done: true });
                    return new Promise(function(res) { waiters.push({ resolve: res }); });
                },
                [Symbol.asyncIterator]: function() { return this; }
            };
        };

        function createInterface(input, output) {
            if (input && typeof input === "object" && "input" in input) {
                return new Interface(input);
            }
            return new Interface({ input: input, output: output });
        }

        var promises = {
            Interface: Interface,
            createInterface: function(opts) {
                var rl = createInterface(opts);
                rl.question = function(query) {
                    return new Promise(function(resolve) {
                        Interface.prototype.question.call(rl, query, resolve);
                    });
                };
                return rl;
            }
        };
        promises.default = promises;
        globalThis.__vaReadlinePromisesModule = promises;

        var mod = {
            Interface: Interface,
            createInterface: createInterface,
            promises: promises,
            clearLine: function(_s, _d, cb) { if (cb) cb(); return true; },
            clearScreenDown: function(_s, cb) { if (cb) cb(); return true; },
            cursorTo: function(_s, _x, _y, cb) { if (typeof _y === "function") cb = _y; if (cb) cb(); return true; },
            moveCursor: function(_s, _dx, _dy, cb) { if (cb) cb(); return true; },
            emitKeypressEvents: function() {}
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:dns & node:dns/promises ----
    var __vaDNSModule = (function() {
        function lookupSync(hostname, options) {
            var res = __vaDNSLookup(String(hostname));
            if (res.error) {
                var err = new Error(res.message || "ENOTFOUND");
                err.code = res.error;
                throw err;
            }
            if (options && options.all) {
                return res.all || [{ address: res.address, family: res.family }];
            }
            return { address: res.address, family: res.family };
        }

        var promises = {
            lookup: function(hostname, options) {
                return new Promise(function(resolve, reject) {
                    try { resolve(lookupSync(hostname, options)); }
                    catch (e) { reject(e); }
                });
            },
            resolve4: function(hostname) {
                return promises.lookup(hostname, { all: true }).then(function(list) {
                    return list.filter(function(x) { return x.family === 4; }).map(function(x) { return x.address; });
                });
            },
            resolve6: function(hostname) {
                return promises.lookup(hostname, { all: true }).then(function(list) {
                    return list.filter(function(x) { return x.family === 6; }).map(function(x) { return x.address; });
                });
            },
            resolve: function(hostname) {
                return promises.lookup(hostname, { all: true }).then(function(list) {
                    return list.map(function(x) { return x.address; });
                });
            }
        };
        promises.default = promises;
        globalThis.__vaDNSPromisesModule = promises;

        var mod = {
            lookup: function(hostname, options, callback) {
                if (typeof options === "function") {
                    callback = options;
                    options = {};
                }
                promises.lookup(hostname, options).then(function(res) {
                    if (options && options.all) callback(null, res);
                    else callback(null, res.address, res.family);
                }, function(err) {
                    callback(err);
                });
            },
            resolve: function(hostname, cb) {
                promises.resolve(hostname).then(function(r) { cb(null, r); }, function(e) { cb(e); });
            },
            resolve4: function(hostname, cb) {
                promises.resolve4(hostname).then(function(r) { cb(null, r); }, function(e) { cb(e); });
            },
            resolve6: function(hostname, cb) {
                promises.resolve6(hostname).then(function(r) { cb(null, r); }, function(e) { cb(e); });
            },
            promises: promises
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:v8 ----
    var __vaV8Module = (function() {
        var mod = {
            getHeapStatistics: function() {
                var used = __vaHeapBytes();
                return {
                    total_heap_size: used,
                    total_heap_size_executable: 0,
                    total_physical_size: used,
                    total_available_size: __vaOSFreemem(),
                    used_heap_size: used,
                    heap_size_limit: __vaOSTotalmem(),
                    malloced_memory: used,
                    external_memory: 0
                };
            },
            getHeapSpaceStatistics: function() {
                var used = __vaHeapBytes();
                return [{
                    space_name: "jsc_heap",
                    space_size: used,
                    space_used_size: used,
                    space_available_size: __vaOSFreemem(),
                    physical_space_size: used
                }];
            },
            serialize: function(value) {
                var json = JSON.stringify({ v: value }, function(_k, v) {
                    if (v instanceof Uint8Array) {
                        return { __vaV8Bytes: Array.prototype.slice.call(v) };
                    }
                    return v;
                });
                return Buffer.from(json, "utf8");
            },
            deserialize: function(buffer) {
                var str = Buffer.from(buffer).toString("utf8");
                var parsed = JSON.parse(str, function(_k, v) {
                    if (v && typeof v === "object" && Array.isArray(v.__vaV8Bytes)) {
                        return Buffer.from(v.__vaV8Bytes);
                    }
                    if (v && typeof v === "object" && v.type === "Buffer" && Array.isArray(v.data)) {
                        return Buffer.from(v.data);
                    }
                    return v;
                });
                return parsed ? parsed.v : undefined;
            },
            cachedDataVersionTag: function() { return 0; }
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:inspector ----
    var __vaInspectorModule = (function() {
        function Session() {}
        Session.prototype.connect = function() {};
        Session.prototype.disconnect = function() {};
        Session.prototype.post = function(_m, _p, cb) {
            if (typeof _p === "function") cb = _p;
            if (typeof cb === "function") cb(null, {});
        };
        var mod = {
            open: function() {},
            close: function() {},
            url: function() { return undefined; },
            waitForDebugger: function() {},
            Session: Session
        };
        mod.default = mod;
        return mod;
    })();

    // ---- node:vm ----
    var __vaVMModule = (function() {
        var vmContexts = new WeakSet();

        function extractFilename(options) {
            if (typeof options === "string") return options;
            if (options && typeof options === "object" && typeof options.filename === "string") {
                return options.filename;
            }
            return "";
        }

        function createContext(sandbox) {
            if (sandbox === undefined) {
                sandbox = {};
            }
            if (sandbox === null || (typeof sandbox !== "object" && typeof sandbox !== "function")) {
                throw new TypeError('The "contextObject" argument must be an object.');
            }
            vmContexts.add(sandbox);
            return sandbox;
        }

        function isContext(obj) {
            return Boolean(obj && (typeof obj === "object" || typeof obj === "function") && vmContexts.has(obj));
        }

        function appendSourceURL(code, filename) {
            if (filename && filename.indexOf("\\n") === -1 && filename.indexOf("\\r") === -1) {
                return code + "\\n//# sourceURL=" + filename;
            }
            return code;
        }

        function makeContextProxy(sandbox) {
            var proxy = new Proxy(sandbox, {
                has: function(_target, prop) {
                    // Return false for Symbol.unscopables, direct eval, and arguments so lexical lookup
                    // works inside `with`; return true for all other keys so sloppy assignments do not
                    // leak onto host globalThis.
                    if (prop === Symbol.unscopables || prop === "eval" || prop === "arguments") return false;
                    return true;
                },
                get: function(target, prop) {
                    if (prop in target) return Reflect.get(target, prop, target);
                    if (prop === "globalThis" || prop === "global" || prop === "self") return proxy;
                    return Reflect.get(globalThis, prop, globalThis);
                },
                set: function(target, prop, value) {
                    return Reflect.set(target, prop, value, target);
                },
                deleteProperty: function(target, prop) {
                    return Reflect.deleteProperty(target, prop);
                }
            });
            return proxy;
        }

        function runInThisContext(code, options) {
            if (typeof code !== "string") {
                throw new TypeError('The "code" argument must be of type string.');
            }
            return __vaVMEvalInThisContext(code, extractFilename(options));
        }

        function runInContext(code, contextifiedObject, options) {
            if (typeof code !== "string") {
                throw new TypeError('The "code" argument must be of type string.');
            }
            if (!isContext(contextifiedObject)) {
                throw new TypeError('The "contextifiedObject" argument must be an vm.Context.');
            }
            var filename = extractFilename(options);
            __vaVMCheckSyntax(code, filename);
            var proxy = makeContextProxy(contextifiedObject);
            var runnerSrc = "(function(__vaProxy) { with (__vaProxy) { return eval(arguments[1]); } })";
            var runner = filename
                ? __vaVMEvalInThisContext(runnerSrc, filename)
                : new Function("__vaProxy", "with (__vaProxy) { return eval(arguments[1]); }");
            var codeToEval = appendSourceURL(code, filename);
            return runner.call(proxy, proxy, codeToEval);
        }

        function runInNewContext(code, sandbox, options) {
            return runInContext(code, createContext(sandbox === undefined ? {} : sandbox), options);
        }

        function Script(code, options) {
            if (typeof code !== "string") {
                throw new TypeError('The "code" argument must be of type string.');
            }
            var filename = extractFilename(options);
            if (!__vaVMCheckSyntax(code, filename)) {
                throw new SyntaxError("Invalid script syntax");
            }
            this._code = code;
            this._filename = filename;
        }
        Script.prototype.runInThisContext = function(options) {
            return runInThisContext(this._code, options !== undefined ? options : this._filename);
        };
        Script.prototype.runInContext = function(contextifiedObject, options) {
            return runInContext(this._code, contextifiedObject, options !== undefined ? options : this._filename);
        };
        Script.prototype.runInNewContext = function(sandbox, options) {
            return runInNewContext(this._code, sandbox, options !== undefined ? options : this._filename);
        };
        Script.prototype.createCachedData = function() {
            return Buffer.alloc(0);
        };

        function compileFunction(code, params, options) {
            if (typeof code !== "string") {
                throw new TypeError('The "code" argument must be of type string.');
            }
            var paramList = Array.isArray(params) ? params.map(String) : [];
            // Validate parameter list + function body natively via Function(...) before wrapping
            // so crafted params or `}); ...` payloads cannot break out of `fnSource`.
            Function.apply(null, paramList.concat([code]));
            var opts = (options && typeof options === "object") ? options : {};
            var filename = typeof opts.filename === "string" ? opts.filename : "";
            if (opts.parsingContext !== undefined && !isContext(opts.parsingContext)) {
                throw new TypeError('The "options.parsingContext" argument must be an vm.Context.');
            }
            var bodyWithSource = appendSourceURL(code, filename);
            var fnSource = "(function(" + paramList.join(",") + "){" + bodyWithSource + "\\n})";
            if (!__vaVMCheckSyntax(fnSource, filename)) {
                throw new SyntaxError("Invalid function syntax");
            }
            if (opts.parsingContext !== undefined) {
                var proxy = makeContextProxy(opts.parsingContext);
                var factorySrc = "(function(__vaProxy) { with (__vaProxy) { return " + fnSource + "; } })";
                var factory = filename
                    ? __vaVMEvalInThisContext(factorySrc, filename)
                    : new Function("__vaProxy", "with (__vaProxy) { return " + fnSource + "; }");
                return factory(proxy);
            }
            return __vaVMEvalInThisContext(fnSource, filename);
        }

        function measureMemory() {
            var bytes = __vaHeapBytes();
            return Promise.resolve({
                total: {
                    jsMemoryEstimate: bytes,
                    jsMemoryRange: [bytes, bytes]
                }
            });
        }

        var mod = {
            Script: Script,
            createContext: createContext,
            isContext: isContext,
            runInThisContext: runInThisContext,
            runInContext: runInContext,
            runInNewContext: runInNewContext,
            compileFunction: compileFunction,
            measureMemory: measureMemory,
            constants: {
                USE_MAIN_CONTEXT_DEFAULT_LOADER: Symbol("vm.USE_MAIN_CONTEXT_DEFAULT_LOADER")
            }
        };
        mod.default = mod;
        return mod;
    })();
    """
}
