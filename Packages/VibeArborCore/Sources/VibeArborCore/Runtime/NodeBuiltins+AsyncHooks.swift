import Foundation
import JavaScriptCore

extension NodeBuiltins {
    static func installAsyncHooksBindings(on context: JSContext) {
        _ = context.evaluateScript(asyncHooksJS)
    }

    private static let asyncHooksJS = """
    var __vaAsyncHooksModule = (function() {
        function cloneStores(base) {
            var copy = Object.create(null);
            if (base) {
                var keys = Object.keys(base);
                for (var i = 0; i < keys.length; i++) {
                    copy[keys[i]] = base[keys[i]];
                }
            }
            return copy;
        }

        function AsyncLocalStorage() {
            this._id = String(__vaAlsNextId++);
        }

        AsyncLocalStorage.prototype.getStore = function() {
            var map = __vaAlsGetActiveStoreMap();
            if (!map) return undefined;
            var val = map[this._id];
            return val === __vaAlsDisabled ? undefined : val;
        };

        AsyncLocalStorage.prototype.run = function(store, callback) {
            if (typeof callback !== "function") {
                throw new TypeError("AsyncLocalStorage.run requires a callback function");
            }
            var args = Array.prototype.slice.call(arguments, 2);
            var nextStores = cloneStores(__vaAlsGetActiveStoreMap());
            nextStores[this._id] = store;
            var nextId = ++__vaAsyncIdCounter;
            __vaAlsEnterFrame(nextStores, nextId, __vaCurrentAsyncId);
            try {
                return callback.apply(undefined, args);
            } finally {
                __vaAlsExitFrame();
            }
        };

        AsyncLocalStorage.prototype.exit = function(callback) {
            if (typeof callback !== "function") {
                throw new TypeError("AsyncLocalStorage.exit requires a callback function");
            }
            var args = Array.prototype.slice.call(arguments, 1);
            var nextStores = cloneStores(__vaAlsGetActiveStoreMap());
            nextStores[this._id] = __vaAlsDisabled;
            var nextId = ++__vaAsyncIdCounter;
            __vaAlsEnterFrame(nextStores, nextId, __vaCurrentAsyncId);
            try {
                return callback.apply(undefined, args);
            } finally {
                __vaAlsExitFrame();
            }
        };

        AsyncLocalStorage.prototype.enterWith = function(store) {
            var cur = __vaAlsCapture();
            var nextStores = cloneStores(cur ? cur.stores : null);
            nextStores[this._id] = store;
            if (cur) {
                cur.stores = nextStores;
            } else {
                __vaAlsEnterFrame(nextStores, __vaCurrentAsyncId, __vaCurrentTriggerAsyncId);
            }
        };

        AsyncLocalStorage.prototype.disable = function() {
            var cur = __vaAlsCapture();
            if (cur && cur.stores) {
                var nextStores = cloneStores(cur.stores);
                nextStores[this._id] = __vaAlsDisabled;
                cur.stores = nextStores;
            }
        };

        AsyncLocalStorage.snapshot = function() {
            var captured = __vaAlsCapture();
            var stores = captured ? captured.stores : null;
            var capturedAsyncId = captured ? captured.asyncId : __vaCurrentAsyncId;
            return function(fn) {
                if (typeof fn !== "function") {
                    throw new TypeError("snapshot runner requires a function");
                }
                var args = Array.prototype.slice.call(arguments, 1);
                if (!stores) {
                    return fn.apply(undefined, args);
                }
                var nextId = ++__vaAsyncIdCounter;
                __vaAlsEnterFrame(stores, nextId, capturedAsyncId);
                try {
                    return fn.apply(undefined, args);
                } finally {
                    __vaAlsExitFrame();
                }
            };
        };

        AsyncLocalStorage.bind = function(fn) {
            if (typeof fn !== "function") {
                throw new TypeError("AsyncLocalStorage.bind requires a function");
            }
            return __vaAlsWrapCallback(fn);
        };

        function AsyncResource(type, options) {
            this.type = String(type || "AsyncResource");
            this._asyncId = ++__vaAsyncIdCounter;
            this._triggerAsyncId = (options && typeof options === "object" && typeof options.triggerAsyncId === "number")
                ? options.triggerAsyncId
                : __vaCurrentAsyncId;
            this._capturedStores = __vaAlsGetActiveStoreMap();
        }
        AsyncResource.prototype.asyncId = function() { return this._asyncId; };
        AsyncResource.prototype.triggerAsyncId = function() { return this._triggerAsyncId; };
        AsyncResource.prototype.runInAsyncScope = function(fn, thisArg) {
            if (typeof fn !== "function") throw new TypeError("fn must be a function");
            var args = Array.prototype.slice.call(arguments, 2);
            __vaAlsEnterFrame(this._capturedStores, this._asyncId, this._triggerAsyncId);
            try {
                return fn.apply(thisArg, args);
            } finally {
                __vaAlsExitFrame();
            }
        };
        AsyncResource.prototype.bind = function(fn, thisArg) {
            var res = this;
            return function() {
                var args = Array.prototype.slice.call(arguments);
                return res.runInAsyncScope.apply(res, [fn, thisArg].concat(args));
            };
        };
        AsyncResource.prototype.emitDestroy = function() { return this; };
        AsyncResource.bind = function(fn, type, thisArg) {
            var resource = new AsyncResource(type || fn.name || "bound-anonymous-fn");
            return resource.bind(fn, thisArg);
        };

        var mod = {
            AsyncLocalStorage: AsyncLocalStorage,
            AsyncResource: AsyncResource,
            executionAsyncId: function() { return __vaCurrentAsyncId; },
            triggerAsyncId: function() { return __vaCurrentTriggerAsyncId; },
            executionAsyncResource: function() { return {}; },
            createHook: function() {
                return {
                    enable: function() { return this; },
                    disable: function() { return this; }
                };
            }
        };
        mod.default = mod;
        return mod;
    })();
    """
}
