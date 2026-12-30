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
    })();
    """
}
