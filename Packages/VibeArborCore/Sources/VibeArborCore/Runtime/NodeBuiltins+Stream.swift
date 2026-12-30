import Foundation
import JavaScriptCore

extension NodeBuiltins {
    static func installStreamBindings(on context: JSContext) {
        _ = context.evaluateScript(streamJS)
    }

    private static let streamJS = """
    // ---- Web Streams (node:stream/web + globals) ----
    (function() {
        function ByteLengthQueuingStrategy(init) {
            this.highWaterMark = init && init.highWaterMark !== undefined ? Number(init.highWaterMark) : 0;
        }
        ByteLengthQueuingStrategy.prototype.size = function(chunk) {
            return chunk ? (chunk.byteLength !== undefined ? chunk.byteLength : (chunk.length || 1)) : 1;
        };

        function CountQueuingStrategy(init) {
            this.highWaterMark = init && init.highWaterMark !== undefined ? Number(init.highWaterMark) : 0;
        }
        CountQueuingStrategy.prototype.size = function() { return 1; };

        function ReadableStream(underlyingSource, strategy) {
            underlyingSource = underlyingSource || {};
            this._queue = [];
            this._waiters = [];
            this._closed = false;
            this._errored = false;
            this._error = undefined;
            this._locked = false;
            this._pulling = false;
            this._pullAgain = false;
            this._underlyingSource = underlyingSource;
            this._strategy = strategy || { highWaterMark: 1 };

            var self = this;
            var controller = {
                get desiredSize() {
                    if (self._errored) return null;
                    if (self._closed) return 0;
                    var hwm = (self._strategy && typeof self._strategy.highWaterMark === "number") ? self._strategy.highWaterMark : 1;
                    return hwm - self._queue.length;
                },
                enqueue: function(chunk) {
                    if (self._closed || self._errored) return;
                    if (self._waiters.length > 0) {
                        var w = self._waiters.shift();
                        w.resolve({ value: chunk, done: false });
                    } else {
                        self._queue.push(chunk);
                    }
                },
                close: function() {
                    if (self._closed || self._errored) return;
                    self._closed = true;
                    while (self._waiters.length > 0) {
                        var w = self._waiters.shift();
                        w.resolve({ value: undefined, done: true });
                    }
                },
                error: function(err) {
                    if (self._closed || self._errored) return;
                    self._errored = true;
                    self._error = err;
                    while (self._waiters.length > 0) {
                        var w = self._waiters.shift();
                        w.reject(err);
                    }
                }
            };
            this._controller = controller;
            if (typeof underlyingSource.start === "function") {
                try {
                    var startRes = underlyingSource.start(controller);
                    if (startRes && typeof startRes.then === "function") {
                        startRes.then(undefined, function(err) { controller.error(err); });
                    }
                } catch (err) {
                    controller.error(err);
                }
            }
        }
        Object.defineProperty(ReadableStream.prototype, "locked", {
            get: function() { return this._locked; }
        });
        ReadableStream.prototype._pullIfNeeded = function(force) {
            var self = this;
            if (self._closed || self._errored) return;
            if (self._pulling) {
                if (force || self._controller.desiredSize > 0) self._pullAgain = true;
                return;
            }
            if (self._queue.length > 0) return;
            if (!force && self._controller.desiredSize <= 0) return;
            if (typeof self._underlyingSource.pull === "function") {
                self._pulling = true;
                self._pullAgain = false;
                try {
                    Promise.resolve(self._underlyingSource.pull(self._controller)).then(function() {
                        self._pulling = false;
                        if (self._pullAgain || self._waiters.length > 0) {
                            self._pullAgain = false;
                            self._pullIfNeeded(self._waiters.length > 0);
                        }
                    }, function(err) {
                        self._pulling = false;
                        self._pullAgain = false;
                        self._controller.error(err);
                    });
                } catch (err) {
                    self._pulling = false;
                    self._pullAgain = false;
                    self._controller.error(err);
                }
            }
        };
        ReadableStream.prototype.getReader = function() {
            if (this._locked) throw new TypeError("ReadableStream is already locked");
            this._locked = true;
            var stream = this;
            return {
                read: function() {
                    if (stream._errored) return Promise.reject(stream._error);
                    if (stream._queue.length > 0) {
                        var val = stream._queue.shift();
                        stream._pullIfNeeded(false);
                        return Promise.resolve({ value: val, done: false });
                    }
                    if (stream._closed) {
                        return Promise.resolve({ value: undefined, done: true });
                    }
                    stream._pullIfNeeded(true);
                    if (stream._queue.length > 0) {
                        return Promise.resolve({ value: stream._queue.shift(), done: false });
                    }
                    if (stream._closed) {
                        return Promise.resolve({ value: undefined, done: true });
                    }
                    return new Promise(function(resolve, reject) {
                        stream._waiters.push({ resolve: resolve, reject: reject });
                    });
                },
                cancel: function(reason) {
                    return stream.cancel(reason);
                },
                releaseLock: function() {
                    stream._locked = false;
                },
                closed: Promise.resolve()
            };
        };
        ReadableStream.prototype.cancel = function(reason) {
            this._closed = true;
            this._queue = [];
            while (this._waiters.length > 0) {
                this._waiters.shift().resolve({ value: undefined, done: true });
            }
            if (typeof this._underlyingSource.cancel === "function") {
                try {
                    return Promise.resolve(this._underlyingSource.cancel(reason));
                } catch (err) {
                    return Promise.reject(err);
                }
            }
            return Promise.resolve();
        };
        ReadableStream.prototype.tee = function() {
            var stream = this;
            var reader = stream.getReader();
            var reading = false;
            var canceled1 = false;
            var canceled2 = false;
            var reason1;
            var reason2;
            var ctrl1, ctrl2;
            var cancelResolve;
            var cancelPromise = new Promise(function(res) { cancelResolve = res; });

            function pullAlgorithm() {
                if (reading) return Promise.resolve();
                reading = true;
                return reader.read().then(function(res) {
                    reading = false;
                    if (res.done) {
                        if (!canceled1) try { ctrl1.close(); } catch (_) {}
                        if (!canceled2) try { ctrl2.close(); } catch (_) {}
                        cancelResolve();
                        return;
                    }
                    var chunk = res.value;
                    if (!canceled1) ctrl1.enqueue(chunk);
                    if (!canceled2) ctrl2.enqueue(chunk);
                }, function(err) {
                    reading = false;
                    if (!canceled1) ctrl1.error(err);
                    if (!canceled2) ctrl2.error(err);
                    cancelResolve();
                });
            }

            var branch1 = new ReadableStream({
                start: function(c) { ctrl1 = c; },
                pull: pullAlgorithm,
                cancel: function(reason) {
                    canceled1 = true;
                    reason1 = reason;
                    if (canceled2) {
                        return Promise.resolve(reader.cancel([reason1, reason2])).then(function() { cancelResolve(); });
                    }
                    return cancelPromise;
                }
            }, { highWaterMark: 0 });

            var branch2 = new ReadableStream({
                start: function(c) { ctrl2 = c; },
                pull: pullAlgorithm,
                cancel: function(reason) {
                    canceled2 = true;
                    reason2 = reason;
                    if (canceled1) {
                        return Promise.resolve(reader.cancel([reason1, reason2])).then(function() { cancelResolve(); });
                    }
                    return cancelPromise;
                }
            }, { highWaterMark: 0 });

            return [branch1, branch2];
        };
        ReadableStream.prototype.pipeTo = function(writable) {
            var reader = this.getReader();
            var writer = writable.getWriter();
            function pump() {
                return reader.read().then(function(res) {
                    if (res.done) {
                        reader.releaseLock();
                        return writer.close().then(function() { writer.releaseLock(); });
                    }
                    return writer.write(res.value).then(pump);
                });
            }
            return pump().catch(function(err) {
                try { reader.releaseLock(); } catch (_) {}
                try { writer.releaseLock(); } catch (_) {}
                throw err;
            });
        };
        ReadableStream.prototype.pipeThrough = function(transform) {
            this.pipeTo(transform.writable);
            return transform.readable;
        };
        ReadableStream.prototype[Symbol.asyncIterator] = function() {
            var reader = this.getReader();
            return {
                next: function() { return reader.read(); },
                return: function() { reader.releaseLock(); return Promise.resolve({ value: undefined, done: true }); },
                [Symbol.asyncIterator]: function() { return this; }
            };
        };

        function WritableStream(underlyingSink) {
            underlyingSink = underlyingSink || {};
            this._sink = underlyingSink;
            this._closed = false;
            this._errored = false;
            this._error = undefined;
            this._locked = false;
            var self = this;
            this._controller = {
                error: function(err) {
                    self._errored = true;
                    self._error = err;
                }
            };
            if (typeof underlyingSink.start === "function") {
                try {
                    underlyingSink.start(this._controller);
                } catch (err) {
                    this._controller.error(err);
                }
            }
        }
        Object.defineProperty(WritableStream.prototype, "locked", {
            get: function() { return this._locked; }
        });
        WritableStream.prototype.getWriter = function() {
            if (this._locked) throw new TypeError("WritableStream is already locked");
            this._locked = true;
            var stream = this;
            return {
                ready: Promise.resolve(),
                closed: Promise.resolve(),
                write: function(chunk) {
                    if (stream._errored) return Promise.reject(stream._error);
                    if (stream._closed) return Promise.reject(new TypeError("WritableStream is closed"));
                    if (typeof stream._sink.write === "function") {
                        try {
                            return Promise.resolve(stream._sink.write(chunk, stream._controller));
                        } catch (err) {
                            return Promise.reject(err);
                        }
                    }
                    return Promise.resolve();
                },
                close: function() {
                    if (stream._closed) return Promise.resolve();
                    stream._closed = true;
                    if (typeof stream._sink.close === "function") {
                        try {
                            return Promise.resolve(stream._sink.close());
                        } catch (err) {
                            return Promise.reject(err);
                        }
                    }
                    return Promise.resolve();
                },
                abort: function(reason) {
                    return stream.abort(reason);
                },
                releaseLock: function() {
                    stream._locked = false;
                }
            };
        };
        WritableStream.prototype.abort = function(reason) {
            this._closed = true;
            if (typeof this._sink.abort === "function") {
                return Promise.resolve(this._sink.abort(reason));
            }
            return Promise.resolve();
        };

        function TransformStream(transformer) {
            transformer = transformer || {};
            var readableCtrl;
            this.readable = new ReadableStream({
                start: function(ctrl) { readableCtrl = ctrl; }
            });
            var transformCtrl = {
                enqueue: function(chunk) { readableCtrl.enqueue(chunk); },
                terminate: function() { readableCtrl.close(); },
                error: function(err) { readableCtrl.error(err); }
            };
            if (typeof transformer.start === "function") {
                try { transformer.start(transformCtrl); } catch (err) { readableCtrl.error(err); }
            }
            this.writable = new WritableStream({
                write: function(chunk) {
                    if (typeof transformer.transform === "function") {
                        return transformer.transform(chunk, transformCtrl);
                    }
                    readableCtrl.enqueue(chunk);
                },
                close: function() {
                    if (typeof transformer.flush === "function") {
                        return Promise.resolve(transformer.flush(transformCtrl)).then(function() {
                            readableCtrl.close();
                        });
                    }
                    readableCtrl.close();
                },
                abort: function(reason) {
                    readableCtrl.error(reason);
                }
            });
        }

        if (typeof globalThis.ReadableStream === "undefined") globalThis.ReadableStream = ReadableStream;
        if (typeof globalThis.WritableStream === "undefined") globalThis.WritableStream = WritableStream;
        if (typeof globalThis.TransformStream === "undefined") globalThis.TransformStream = TransformStream;
        if (typeof globalThis.ByteLengthQueuingStrategy === "undefined") globalThis.ByteLengthQueuingStrategy = ByteLengthQueuingStrategy;
        if (typeof globalThis.CountQueuingStrategy === "undefined") globalThis.CountQueuingStrategy = CountQueuingStrategy;

        globalThis.__vaStreamWebModule = {
            ReadableStream: globalThis.ReadableStream,
            WritableStream: globalThis.WritableStream,
            TransformStream: globalThis.TransformStream,
            ByteLengthQueuingStrategy: globalThis.ByteLengthQueuingStrategy,
            CountQueuingStrategy: globalThis.CountQueuingStrategy
        };
        globalThis.__vaStreamWebModule.default = globalThis.__vaStreamWebModule;
    })();

    // ---- Node Streams (node:stream & node:stream/promises) ----
    var __vaStreamModule = (function() {
        function Stream() {
            EventEmitter.call(this);
        }
        Stream.prototype = Object.create(EventEmitter.prototype);
        Stream.prototype.constructor = Stream;
        Stream.prototype.pipe = function(dest, options) {
            var src = this;
            var end = !options || options.end !== false;
            function onData(chunk) {
                if (typeof dest.write === "function") {
                    var ok = dest.write(chunk);
                    if (ok === false && typeof src.pause === "function") {
                        src.pause();
                    }
                }
            }
            function onDrain() {
                if (typeof src.resume === "function") src.resume();
            }
            function onEnd() {
                if (end && typeof dest.end === "function") dest.end();
            }
            function onError(err) {
                if (dest.listenerCount && dest.listenerCount("error") > 0) {
                    dest.emit("error", err);
                }
            }
            src.on("data", onData);
            dest.on("drain", onDrain);
            if (end) src.once("end", onEnd);
            src.on("error", onError);
            dest.emit("pipe", src);
            return dest;
        };

        function Readable(options) {
            Stream.call(this);
            options = options || {};
            this._buffer = [];
            this._ended = false;
            this._endEmitted = false;
            this._paused = true;
            this._flowing = false;
            this._reading = false;
            this._encoding = options.encoding || null;
            this._objectMode = Boolean(options.objectMode);
            this.destroyed = false;
            this.readable = true;
            if (typeof options.read === "function") this._read = options.read;
            if (typeof options.destroy === "function") this._destroy = options.destroy;
        }
        Readable.prototype = Object.create(Stream.prototype);
        Readable.prototype.constructor = Readable;

        Readable.prototype._read = function() {};

        Readable.prototype.setEncoding = function(enc) {
            this._encoding = enc ? String(enc) : null;
            return this;
        };

        Readable.prototype._formatChunk = function(chunk) {
            if (chunk === null || chunk === undefined) return chunk;
            if (this._encoding && typeof chunk !== "string") {
                return Buffer.from(chunk).toString(this._encoding);
            }
            return chunk;
        };

        Readable.prototype.on = function(event, listener) {
            var res = EventEmitter.prototype.on.call(this, event, listener);
            if (event === "data") {
                this.resume();
            } else if (event === "readable") {
                this._maybeRead();
            }
            return res;
        };
        Readable.prototype.addListener = Readable.prototype.on;

        Readable.prototype._maybeRead = function() {
            if (this._reading || this._ended || this.destroyed) return;
            this._reading = true;
            try {
                this._read(16384);
            } catch (err) {
                this.destroy(err);
            } finally {
                this._reading = false;
            }
        };

        Readable.prototype.push = function(chunk, encoding) {
            if (this.destroyed) return false;
            if (chunk === null) {
                this._ended = true;
                this._drain();
                return false;
            }
            var item = chunk;
            if (!this._objectMode) {
                if (typeof chunk === "string") {
                    item = this._encoding ? chunk : Buffer.from(chunk, encoding || "utf8");
                } else if (chunk instanceof Uint8Array && !Buffer.isBuffer(chunk)) {
                    item = Buffer.from(chunk);
                }
            }
            this._buffer.push(item);
            this._drain();
            return this._buffer.length < 16;
        };

        Readable.prototype.unshift = function(chunk) {
            if (chunk !== null && chunk !== undefined) {
                this._buffer.unshift(chunk);
            }
        };

        Readable.prototype._drain = function() {
            var self = this;
            if (self._draining) return;
            self._draining = true;
            queueMicrotask(function() {
                self._draining = false;
                if (self.destroyed) return;
                if (self._flowing && !self._paused) {
                    while (self._buffer.length > 0 && self._flowing && !self._paused && !self.destroyed) {
                        var next = self._buffer.shift();
                        self.emit("data", self._formatChunk(next));
                    }
                    if (self._buffer.length === 0 && !self._ended && self._flowing && !self._paused) {
                        self._maybeRead();
                    }
                    if (self._ended && self._buffer.length === 0 && !self._endEmitted) {
                        self._endEmitted = true;
                        self.emit("end");
                    }
                } else {
                    if (self._buffer.length > 0) {
                        self.emit("readable");
                    }
                    if (self._ended && self._buffer.length === 0 && !self._endEmitted) {
                        self._endEmitted = true;
                        self.emit("end");
                    }
                }
            });
        };

        Readable.prototype.read = function() {
            if (this._buffer.length > 0) {
                var chunk = this._buffer.shift();
                if (this._buffer.length === 0 && !this._ended) {
                    this._maybeRead();
                }
                if (this._ended && this._buffer.length === 0 && !this._endEmitted) {
                    var self = this;
                    queueMicrotask(function() {
                        if (!self._endEmitted) {
                            self._endEmitted = true;
                            self.emit("end");
                        }
                    });
                }
                return this._formatChunk(chunk);
            }
            if (!this._ended) {
                this._maybeRead();
                if (this._buffer.length > 0) {
                    return this._formatChunk(this._buffer.shift());
                }
            }
            if (this._ended && !this._endEmitted) {
                var s = this;
                queueMicrotask(function() {
                    if (!s._endEmitted) {
                        s._endEmitted = true;
                        s.emit("end");
                    }
                });
            }
            return null;
        };

        Readable.prototype.pause = function() {
            this._paused = true;
            this._flowing = false;
            this.emit("pause");
            return this;
        };

        Readable.prototype.resume = function() {
            this._paused = false;
            this._flowing = true;
            this.emit("resume");
            this._drain();
            return this;
        };

        Readable.prototype.unpipe = function() {
            this.pause();
            return this;
        };

        Readable.prototype.destroy = function(err) {
            if (this.destroyed) return this;
            this.destroyed = true;
            this.readable = false;
            var self = this;
            queueMicrotask(function() {
                if (err) self.emit("error", err);
                self.emit("close");
            });
            return this;
        };

        Readable.prototype[Symbol.asyncIterator] = function() {
            var self = this;
            var queue = [];
            var waiters = [];
            var done = self._endEmitted;
            var failure = null;

            self.on("data", function(chunk) {
                if (waiters.length > 0) {
                    waiters.shift().resolve({ value: chunk, done: false });
                } else {
                    queue.push(chunk);
                }
            });
            self.once("end", function() {
                done = true;
                while (waiters.length > 0) {
                    waiters.shift().resolve({ value: undefined, done: true });
                }
            });
            self.once("error", function(err) {
                failure = err;
                done = true;
                while (waiters.length > 0) {
                    waiters.shift().reject(err);
                }
            });

            return {
                next: function() {
                    if (failure) {
                        var err = failure;
                        failure = null;
                        return Promise.reject(err);
                    }
                    if (queue.length > 0) {
                        return Promise.resolve({ value: queue.shift(), done: false });
                    }
                    if (done) {
                        return Promise.resolve({ value: undefined, done: true });
                    }
                    return new Promise(function(resolve, reject) {
                        waiters.push({ resolve: resolve, reject: reject });
                    });
                },
                return: function() {
                    self.destroy();
                    return Promise.resolve({ value: undefined, done: true });
                },
                [Symbol.asyncIterator]: function() { return this; }
            };
        };

        Readable.from = function(iterable, options) {
            options = options || {};
            var objectMode = options.objectMode !== undefined ? Boolean(options.objectMode) : true;
            var r = new Readable(Object.assign({}, options, { objectMode: objectMode }));
            if (typeof iterable === "string" || iterable instanceof Uint8Array) {
                r.push(iterable);
                r.push(null);
                return r;
            }
            if (iterable && typeof iterable[Symbol.asyncIterator] === "function") {
                var asyncIter = iterable[Symbol.asyncIterator]();
                r._read = function() {
                    if (r._asyncReading) return;
                    r._asyncReading = true;
                    Promise.resolve(asyncIter.next()).then(function(step) {
                        r._asyncReading = false;
                        if (step.done) r.push(null);
                        else r.push(step.value);
                    }, function(err) {
                        r._asyncReading = false;
                        r.destroy(err);
                    });
                };
                return r;
            }
            if (iterable && typeof iterable[Symbol.iterator] === "function") {
                var syncIter = iterable[Symbol.iterator]();
                r._read = function() {
                    try {
                        while (true) {
                            var step = syncIter.next();
                            if (step.done) {
                                r.push(null);
                                break;
                            }
                            if (!r.push(step.value)) break;
                        }
                    } catch (err) {
                        r.destroy(err);
                    }
                };
                return r;
            }
            throw new TypeError("Readable.from requires an iterable or async iterable");
        };

        Readable.toWeb = function(nodeReadable) {
            return new globalThis.ReadableStream({
                start: function(controller) {
                    nodeReadable.on("data", function(chunk) { controller.enqueue(chunk); });
                    nodeReadable.once("end", function() { controller.close(); });
                    nodeReadable.once("error", function(err) { controller.error(err); });
                },
                cancel: function() { nodeReadable.destroy(); }
            });
        };

        Readable.fromWeb = function(webStream, options) {
            var reader = webStream.getReader();
            var r = new Readable(options);
            r._read = function() {
                reader.read().then(function(res) {
                    if (res.done) r.push(null);
                    else r.push(res.value);
                }, function(err) {
                    r.destroy(err);
                });
            };
            return r;
        };

        function Writable(options) {
            Stream.call(this);
            options = options || {};
            this._objectMode = Boolean(options.objectMode);
            this._ending = false;
            this._ended = false;
            this._finished = false;
            this._corked = 0;
            this._pending = [];
            this.destroyed = false;
            this.writable = true;
            if (typeof options.write === "function") this._write = options.write;
            if (typeof options.final === "function") this._final = options.final;
            if (typeof options.destroy === "function") this._destroy = options.destroy;
        }
        Writable.prototype = Object.create(Stream.prototype);
        Writable.prototype.constructor = Writable;

        Writable.prototype._write = function(chunk, encoding, callback) {
            callback();
        };

        Writable.prototype.cork = function() {
            this._corked++;
        };

        Writable.prototype.uncork = function() {
            if (this._corked > 0) this._corked--;
            if (this._corked === 0) this._flushQueue();
        };

        Writable.prototype._flushQueue = function() {
            if (this._writing || this._corked > 0 || this.destroyed) return;
            if (this._pending.length === 0) {
                if (this._ending && !this._finished) {
                    this._finish();
                }
                return;
            }
            var item = this._pending.shift();
            this._writing = true;
            var self = this;
            var doneCalled = false;
            function onWriteDone(err) {
                if (doneCalled) return;
                doneCalled = true;
                self._writing = false;
                if (err) {
                    if (item.cb) item.cb(err);
                    self.destroy(err);
                    return;
                }
                if (item.cb) item.cb();
                if (self._pending.length === 0) {
                    self.emit("drain");
                }
                self._flushQueue();
            }
            try {
                this._write(item.chunk, item.encoding, onWriteDone);
            } catch (err) {
                onWriteDone(err);
            }
        };

        Writable.prototype._finish = function() {
            if (this._finished) return;
            this._finished = true;
            var self = this;
            function emitFinish() {
                self._ended = true;
                self.emit("finish");
                if (typeof self._endCb === "function") {
                    var cb = self._endCb;
                    self._endCb = null;
                    cb();
                }
            }
            if (typeof this._final === "function") {
                try {
                    this._final(function(err) {
                        if (err) self.destroy(err);
                        else emitFinish();
                    });
                } catch (err) {
                    this.destroy(err);
                }
            } else {
                queueMicrotask(emitFinish);
            }
        };

        Writable.prototype.write = function(chunk, encoding, callback) {
            if (typeof encoding === "function") {
                callback = encoding;
                encoding = "utf8";
            }
            if (this._ending || this._ended) {
                var err = new Error("write after end");
                if (typeof callback === "function") callback(err);
                else this.emit("error", err);
                return false;
            }
            var normalized = chunk;
            if (!this._objectMode && typeof chunk === "string") {
                normalized = Buffer.from(chunk, encoding || "utf8");
            }
            this._pending.push({ chunk: normalized, encoding: encoding || "utf8", cb: callback });
            this._flushQueue();
            return this._pending.length < 16;
        };

        Writable.prototype.end = function(chunk, encoding, callback) {
            if (typeof chunk === "function") {
                callback = chunk;
                chunk = undefined;
            } else if (typeof encoding === "function") {
                callback = encoding;
                encoding = undefined;
            }
            if (chunk !== undefined && chunk !== null) {
                this.write(chunk, encoding);
            }
            this._ending = true;
            if (typeof callback === "function") {
                if (this._finished && this._ended) queueMicrotask(callback);
                else this._endCb = callback;
            }
            this._flushQueue();
            return this;
        };

        Writable.prototype.destroy = function(err) {
            if (this.destroyed) return this;
            this.destroyed = true;
            this.writable = false;
            var self = this;
            queueMicrotask(function() {
                if (err) self.emit("error", err);
                self.emit("close");
            });
            return this;
        };

        Writable.toWeb = function(nodeWritable) {
            return new globalThis.WritableStream({
                write: function(chunk) {
                    return new Promise(function(resolve, reject) {
                        nodeWritable.write(chunk, function(err) {
                            if (err) reject(err);
                            else resolve();
                        });
                    });
                },
                close: function() {
                    return new Promise(function(resolve) {
                        nodeWritable.end(resolve);
                    });
                },
                abort: function(reason) {
                    nodeWritable.destroy(reason);
                }
            });
        };

        Writable.fromWeb = function(webWritable) {
            var writer = webWritable.getWriter();
            return new Writable({
                write: function(chunk, enc, cb) {
                    writer.write(chunk).then(function() { cb(); }, cb);
                },
                final: function(cb) {
                    writer.close().then(function() { cb(); }, cb);
                }
            });
        };

        function Duplex(options) {
            Readable.call(this, options);
            Writable.call(this, options);
            options = options || {};
            if (typeof options.read === "function") this._read = options.read;
            if (typeof options.write === "function") this._write = options.write;
            if (typeof options.final === "function") this._final = options.final;
        }
        Duplex.prototype = Object.create(Readable.prototype);
        Object.getOwnPropertyNames(Writable.prototype).forEach(function(key) {
            if (key !== "constructor" && !(key in Duplex.prototype)) {
                Duplex.prototype[key] = Writable.prototype[key];
            }
        });
        Duplex.prototype.constructor = Duplex;

        function Transform(options) {
            Duplex.call(this, options);
            options = options || {};
            if (typeof options.transform === "function") this._transform = options.transform;
            if (typeof options.flush === "function") this._flush = options.flush;
        }
        Transform.prototype = Object.create(Duplex.prototype);
        Transform.prototype.constructor = Transform;
        Transform.prototype._transform = function(chunk, encoding, callback) {
            callback(null, chunk);
        };
        Transform.prototype._write = function(chunk, encoding, callback) {
            var self = this;
            this._transform(chunk, encoding, function(err, data) {
                if (err) return callback(err);
                if (data !== undefined && data !== null) self.push(data);
                callback();
            });
        };
        Transform.prototype._final = function(callback) {
            var self = this;
            function done(err, data) {
                if (err) return callback(err);
                if (data !== undefined && data !== null) self.push(data);
                self.push(null);
                callback();
            }
            if (typeof this._flush === "function") {
                this._flush(done);
            } else {
                done();
            }
        };

        function PassThrough(options) {
            Transform.call(this, options);
        }
        PassThrough.prototype = Object.create(Transform.prototype);
        PassThrough.prototype.constructor = PassThrough;

        function finished(stream, opts, callback) {
            if (typeof opts === "function") {
                callback = opts;
                opts = {};
            }
            opts = opts || {};
            var done = false;
            function finish(err) {
                if (done) return;
                done = true;
                cleanup();
                if (typeof callback === "function") callback(err);
            }
            function onFinish() { finish(); }
            function onEnd() {
                if (!stream.writable || stream._ended || stream._finished) finish();
            }
            function onClose() { finish(); }
            function onError(err) { finish(err); }
            function cleanup() {
                if (typeof stream.off === "function") {
                    stream.off("finish", onFinish);
                    stream.off("end", onEnd);
                    stream.off("close", onClose);
                    stream.off("error", onError);
                }
            }
            if (stream._ended || stream._endEmitted || stream._finished) {
                queueMicrotask(function() { finish(); });
                return cleanup;
            }
            stream.on("finish", onFinish);
            stream.on("end", onEnd);
            stream.on("close", onClose);
            stream.on("error", onError);
            return cleanup;
        }

        function pipeline() {
            var streams = Array.prototype.slice.call(arguments);
            var cb = typeof streams[streams.length - 1] === "function" ? streams.pop() : null;
            if (streams.length < 2) {
                var err = new TypeError("pipeline requires at least 2 streams");
                if (cb) { cb(err); return; }
                throw err;
            }
            var settled = false;
            function complete(err) {
                if (settled) return;
                settled = true;
                if (cb) cb(err);
            }
            var cur = streams[0];
            if (typeof cur === "function") cur = Readable.from(cur());
            for (var i = 1; i < streams.length; i++) {
                var next = streams[i];
                if (typeof cur.on === "function") {
                    cur.on("error", complete);
                }
                cur = cur.pipe(next);
            }
            var last = streams[streams.length - 1];
            finished(last, function(err) {
                complete(err);
            });
            return last;
        }

        function addAbortSignal(signal, stream) {
            if (!signal || typeof signal.addEventListener !== "function") return stream;
            if (signal.aborted) {
                stream.destroy(signal.reason || new DOMException("Aborted", "AbortError"));
                return stream;
            }
            signal.addEventListener("abort", function() {
                stream.destroy(signal.reason || new DOMException("Aborted", "AbortError"));
            });
            return stream;
        }

        var promises = {
            pipeline: function() {
                var args = Array.prototype.slice.call(arguments);
                return new Promise(function(resolve, reject) {
                    args.push(function(err, val) {
                        if (err) reject(err);
                        else resolve(val);
                    });
                    pipeline.apply(undefined, args);
                });
            },
            finished: function(stream, opts) {
                return new Promise(function(resolve, reject) {
                    finished(stream, opts || {}, function(err) {
                        if (err) reject(err);
                        else resolve();
                    });
                });
            }
        };

        var mod = {
            Stream: Stream,
            Readable: Readable,
            Writable: Writable,
            Duplex: Duplex,
            Transform: Transform,
            PassThrough: PassThrough,
            pipeline: pipeline,
            finished: finished,
            addAbortSignal: addAbortSignal,
            promises: promises,
            ReadableStream: globalThis.ReadableStream,
            WritableStream: globalThis.WritableStream,
            TransformStream: globalThis.TransformStream
        };
        mod.default = mod;
        promises.default = promises;
        globalThis.__vaStreamPromisesModule = promises;
        return mod;
    })();
    """
}
