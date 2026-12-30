import Foundation

/// Thread-safe cached locator and loader for `ToolingRuntime/<filename>` JS assets
/// (e.g. `node26-polyfills.js`).
public final class ToolingAssetsLocator: @unchecked Sendable {
    public static let shared = ToolingAssetsLocator()

    private let lock = NSLock()
    private var cachedScripts: [String: String] = [:]

    public init() {}

    /// Resolves the directory containing `ToolingRuntime` assets using:
    /// 1. Explicit `explicitDirectoryURL`
    /// 2. Environment variable `VIBEARBOR_TOOLING_RUNTIME_DIR`
    /// 3. `Bundle.main.url(forResource: "ToolingRuntime", withExtension: nil)`
    /// 4. Repo-relative `Native/build/ToolingRuntime` walking ancestors from `#filePath` (macOS `swift test`)
    public func resolveAssetURL(
        filename: String,
        explicitDirectoryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let fm = FileManager.default
        if let explicitDirectoryURL {
            let candidate = explicitDirectoryURL.appendingPathComponent(filename, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        if let envDir = environment["VIBEARBOR_TOOLING_RUNTIME_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envDir.isEmpty
        {
            let candidate = URL(fileURLWithPath: envDir, isDirectory: true)
                .appendingPathComponent(filename, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        if let bundleDir = Bundle.main.url(forResource: "ToolingRuntime", withExtension: nil) {
            let candidate = bundleDir.appendingPathComponent(filename, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        var current = URL(fileURLWithPath: #filePath, isDirectory: false).deletingLastPathComponent()
        for _ in 0..<10 {
            let candidate = current
                .appendingPathComponent("Native/build/ToolingRuntime", isDirectory: true)
                .appendingPathComponent(filename, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }

        return nil
    }

    /// Loads and caches the UTF-8 contents of `ToolingRuntime/<filename>`.
    public func loadScript(
        named filename: String,
        explicitDirectoryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let cacheKey = [
            explicitDirectoryURL?.path ?? "",
            environment["VIBEARBOR_TOOLING_RUNTIME_DIR"] ?? "",
            filename,
        ].joined(separator: "\u{0}")

        if let cached = lock.withLock({ cachedScripts[cacheKey] }) {
            return cached
        }

        guard let url = resolveAssetURL(
            filename: filename,
            explicitDirectoryURL: explicitDirectoryURL,
            environment: environment
        ),
            let contents = try? String(contentsOf: url, encoding: .utf8),
            !contents.isEmpty
        else {
            return nil
        }

        lock.withLock {
            cachedScripts[cacheKey] = contents
        }
        return contents
    }

    /// Built-in minimal JS fallback for core ES2025/ES2026 methods if `node26-polyfills.js` is absent.
    public static let minimalPolyfillFallbackJS = """
    (function() {
      var g = globalThis;
      function def(target, key, fn) {
        Object.defineProperty(target, key, { value: fn, writable: true, enumerable: false, configurable: true });
      }
      if (typeof Map.prototype.getOrInsert !== "function") {
        def(Map.prototype, "getOrInsert", function(key, defVal) {
          if (this.has(key)) return this.get(key);
          this.set(key, defVal);
          return defVal;
        });
      }
      if (typeof Map.prototype.getOrInsertComputed !== "function") {
        def(Map.prototype, "getOrInsertComputed", function(key, cb) {
          if (typeof cb !== "function") throw new TypeError("callback must be a function");
          if (this.has(key)) return this.get(key);
          var v = cb(key);
          this.set(key, v);
          return v;
        });
      }
      if (typeof WeakMap.prototype.getOrInsert !== "function") {
        def(WeakMap.prototype, "getOrInsert", function(key, defVal) {
          if (this.has(key)) return this.get(key);
          this.set(key, defVal);
          return defVal;
        });
      }
      if (typeof WeakMap.prototype.getOrInsertComputed !== "function") {
        def(WeakMap.prototype, "getOrInsertComputed", function(key, cb) {
          if (typeof cb !== "function") throw new TypeError("callback must be a function");
          if (this.has(key)) return this.get(key);
          var v = cb(key);
          this.set(key, v);
          return v;
        });
      }
      if (typeof g.Iterator === "undefined") {
        g.Iterator = function Iterator() { throw new TypeError("Abstract class Iterator"); };
      }
      if (typeof g.Iterator.concat !== "function") {
        def(g.Iterator, "concat", function() {
          var items = Array.prototype.slice.call(arguments);
          var methods = [];
          for (var i = 0; i < items.length; i++) {
            var it = items[i];
            if (!it || (typeof it !== "object" && typeof it !== "function") || typeof it[Symbol.iterator] !== "function") {
              throw new TypeError("Iterator.concat requires iterables");
            }
            methods.push({ target: it, fn: it[Symbol.iterator] });
          }
          var idx = 0, cur = null;
          var iter = {
            next: function() {
              while (idx < methods.length) {
                if (!cur) cur = methods[idx].fn.call(methods[idx].target);
                var step = cur.next();
                if (!step.done) return step;
                cur = null; idx++;
              }
              return { value: undefined, done: true };
            },
            [Symbol.iterator]: function() { return this; }
          };
          return iter;
        });
      }
      if (typeof Promise.try !== "function") {
        def(Promise, "try", function(fn) {
          var args = Array.prototype.slice.call(arguments, 1);
          return new this(function(resolve, reject) {
            try { resolve(fn.apply(undefined, args)); } catch (e) { reject(e); }
          });
        });
      }
      if (typeof Error.isError !== "function") {
        def(Error, "isError", function(v) {
          return v !== null && typeof v === "object" && (v instanceof Error || Object.prototype.toString.call(v) === "[object Error]");
        });
      }
      if (typeof RegExp.escape !== "function") {
        def(RegExp, "escape", function(s) {
          if (typeof s !== "string") throw new TypeError("RegExp.escape requires a string");
          return s.replace(/[\\\\^$.*+?()[\\]{}|\\/]/g, "\\\\$&");
        });
      }
      if (!Error.__vaV8PrepareStackTraceWrapped) {
        Object.defineProperty(Error, "__vaV8PrepareStackTraceWrapped", { value: true, writable: false, enumerable: false, configurable: true });
        if (typeof Error.stackTraceLimit === "undefined") {
          Object.defineProperty(Error, "stackTraceLimit", { value: 10, writable: true, enumerable: false, configurable: true });
        }
        var origCap = typeof Error.captureStackTrace === "function" ? Error.captureStackTrace : null;
        function CallSite(f) { this._f = f; }
        CallSite.prototype.getFileName = function() { return this._f.fn; };
        CallSite.prototype.getScriptNameOrSourceURL = function() { return this._f.fn; };
        CallSite.prototype.getFunctionName = function() { return this._f.func; };
        CallSite.prototype.getLineNumber = function() { return this._f.ln; };
        CallSite.prototype.getColumnNumber = function() { return this._f.col; };
        CallSite.prototype.getTypeName = function() { return this._f.type; };
        CallSite.prototype.getMethodName = function() { return this._f.meth; };
        CallSite.prototype.getThis = function() { return undefined; };
        CallSite.prototype.getFunction = function() { return undefined; };
        CallSite.prototype.getEvalOrigin = function() { return this._f.evOrg; };
        CallSite.prototype.isToplevel = function() { return this._f.top; };
        CallSite.prototype.isEval = function() { return this._f.ev; };
        CallSite.prototype.isNative = function() { return this._f.nat; };
        CallSite.prototype.isConstructor = function() { return this._f.ctor; };
        CallSite.prototype.isAsync = function() { return this._f.asyn; };
        CallSite.prototype.isPromiseAll = function() { return false; };
        CallSite.prototype.getPromiseIndex = function() { return null; };
        CallSite.prototype.toString = function() {
          var f = this._f, loc = f.nat ? "native" : (f.fn ? f.fn + (f.ln !== null ? ":" + f.ln + (f.col !== null ? ":" + f.col : "") : "") : (f.ev ? (f.evOrg || "eval") : "<anonymous>"));
          var pre = (f.asyn ? "async " : "") + (f.ctor ? "new " : "");
          if (f.func) return pre + f.func + " (" + loc + ")";
          if (f.type && f.meth) return pre + f.type + "." + f.meth + " (" + loc + ")";
          return pre + loc;
        };
        function parseLoc(raw) {
          var loc = raw.trim();
          if (!loc || loc === "[native code]" || loc === "native") return { fn: null, ln: null, col: null, nat: loc === "[native code]" || loc === "native" };
          if (loc === "<anonymous>") return { fn: null, ln: null, col: null, nat: false };
          var m = /^(.*):(\\d+):(\\d+)$/.exec(loc);
          if (m) return { fn: m[1] || null, ln: Number(m[2]), col: Number(m[3]), nat: false };
          m = /^(.*):(\\d+)$/.exec(loc);
          if (m && !/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\/[^\\/]+$/.test(m[1])) return { fn: m[1] || null, ln: Number(m[2]), col: null, nat: false };
          return { fn: loc, ln: null, col: null, nat: false };
        }
        function splitTM(raw) {
          var am = /\\s+\\[as\\s+([^\\]]+)\\]$/.exec(raw);
          var cl = raw.replace(/\\s+\\[as\\s+([^\\]]+)\\]$/, "").trim();
          if (!cl || cl === "<anonymous>") return { func: null, type: null, meth: null };
          var d = cl.lastIndexOf(".");
          if (d > 0 && d < cl.length - 1 && !/\\s/.test(cl) && cl.indexOf("<") < 0) return { func: cl, type: cl.slice(0, d), meth: am ? am[1] : cl.slice(d + 1) };
          return { func: cl, type: null, meth: am ? am[1] : null };
        }
        function isLocPre(s) {
          return s.indexOf("file://") === 0 || s.indexOf("http://") === 0 || s.indexOf("https://") === 0 || s[0] === "/" || s.indexOf("./") === 0 || s.indexOf("../") === 0 || s[0] === "[" || /^[a-zA-Z]:[\\\\/]/.test(s);
        }
        function parseLine(rawLine, trimmed, isV8) {
          var rFn = "", rLoc = "", asyn = false, ctor = false, ev = false, evOrg = undefined, top = false;
          if (isV8) {
            var rest = trimmed.slice(3).trim();
            if (rest.indexOf("async ") === 0) { asyn = true; rest = rest.slice(6).trim(); }
            if (rest.indexOf("new ") === 0) { ctor = true; rest = rest.slice(4).trim(); }
            if (rest.slice(-1) === ")") {
              var dep = 0, oi = -1;
              for (var k = rest.length - 1; k >= 0; k--) {
                if (rest[k] === ")") dep++;
                else if (rest[k] === "(" && --dep === 0) { oi = k; break; }
              }
              if (oi > 0 && rest[oi - 1] === " ") { rFn = rest.slice(0, oi).trim(); rLoc = rest.slice(oi + 1, -1).trim(); }
              else rLoc = rest;
            } else rLoc = rest;
            if (rLoc.indexOf("eval at ") === 0) {
              ev = true;
              var lc = rLoc.lastIndexOf(", ");
              if (lc > 0) { evOrg = rLoc.slice(0, lc).trim(); rLoc = rLoc.slice(lc + 2).trim(); }
              else { evOrg = rLoc; rLoc = ""; }
            }
          } else {
            var ai = trimmed.indexOf("@");
            if (ai === 0) rLoc = trimmed.slice(1);
            else if (ai > 0 && !isLocPre(trimmed)) { rFn = trimmed.slice(0, ai); rLoc = trimmed.slice(ai + 1); }
            else rLoc = trimmed;
            if (rLoc.indexOf("eval code@") === 0) { ev = true; evOrg = "eval code"; rLoc = rLoc.slice(10); }
            if (rFn.indexOf("async ") === 0) { asyn = true; rFn = rFn.slice(6).trim(); }
            if (rFn.indexOf("new ") === 0) { ctor = true; rFn = rFn.slice(4).trim(); }
          }
          var nm;
          if (!isV8 && rFn === "eval code") { ev = true; evOrg = rLoc || "eval code"; nm = { func: null, type: null, meth: null }; }
          else if (!isV8 && (rFn === "global code" || rFn === "module code")) { top = true; nm = { func: null, type: null, meth: null }; }
          else nm = splitTM(rFn);
          var lc2 = parseLoc(rLoc);
          top = top || (!ev && !lc2.nat && !nm.func && lc2.fn !== null);
          return { fn: lc2.fn, func: nm.func, ln: lc2.ln, col: lc2.col, type: nm.type, meth: nm.meth, evOrg: evOrg, top: top, ev: ev, nat: lc2.nat, ctor: ctor, asyn: asyn, raw: rawLine };
        }
        def(Error, "captureStackTrace", function __vaCaptureStackTrace(targetObject, constructorOpt) {
          if (targetObject === null || (typeof targetObject !== "object" && typeof targetObject !== "function")) {
            throw new TypeError("invalid targetObject for Error.captureStackTrace");
          }
          var rawLim = Error.stackTraceLimit, lim = rawLim === Infinity ? Infinity : (isNaN(Number(rawLim)) || Number(rawLim) <= 0 ? 0 : (!isFinite(Number(rawLim)) ? Infinity : Math.floor(Number(rawLim))));
          var hasCtor = typeof constructorOpt === "function", probe = {}, nativeCtor = false;
          if (origCap) {
            try { origCap.call(Error, probe, hasCtor ? constructorOpt : __vaCaptureStackTrace); nativeCtor = hasCtor; }
            catch (e) { probe.stack = new Error().stack; }
          } else { probe.stack = new Error().stack; }
          var rawStr = typeof probe.stack === "string" ? probe.stack : "";
          var lines = rawStr && lim > 0 ? rawStr.split(/\\r?\\n/) : [], frames = [];
          var hasV8 = lines.some(function(l) { return /^\\s*at\\s+/.test(l); });
          for (var i = 0; i < lines.length; i++) {
            var rl = lines[i], tr = rl.trim();
            if (!tr) continue;
            var isV8Line = /^\\s*at\\s+/.test(rl);
            if (!isV8Line && hasV8 && frames.length === 0 && tr.indexOf("@") < 0 && tr.indexOf("[native code]") < 0) continue;
            frames.push(parseLine(rl, tr, isV8Line));
          }
          for (var j = frames.length - 1; j >= 0; j--) {
            if (frames[j].func === "__vaCaptureStackTrace") { frames = frames.slice(j + 1); break; }
          }
          if (hasCtor && frames.length > 0 && constructorOpt.name) {
            var cn = constructorOpt.name, mi = -1;
            for (var m = 0; m < frames.length; m++) {
              if (frames[m].func === cn || frames[m].meth === cn || (frames[m].func && frames[m].func.slice(-(cn.length + 1)) === "." + cn)) { mi = m; break; }
            }
            if (mi >= 0) { frames = frames.slice(mi + 1); }
            else if (!nativeCtor) { frames = []; }
          }
          if (isFinite(lim)) frames = frames.slice(0, lim);
          var fbRaw = frames.map(function(f) { return f.raw; }).join("\\n");
          var sites = frames.map(function(f) { return new CallSite(f); });
          var cached, hasCached = false, preparing = false;
          Object.defineProperty(targetObject, "stack", {
            configurable: true, enumerable: false,
            get: function() {
              if (hasCached) return cached;
              if (preparing) return fbRaw;
              var prep = Error.prepareStackTrace;
              if (typeof prep === "function") {
                preparing = true;
                try { cached = prep.call(Error, targetObject, sites); hasCached = true; return cached; }
                finally { preparing = false; }
              }
              cached = fbRaw; hasCached = true; return cached;
            },
            set: function(v) { cached = v; hasCached = true; }
          });
        });
      }
    })();
    """
}
