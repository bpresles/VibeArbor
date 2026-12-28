/**
 * Minimal JavaScriptCore (JITless JSContext) global guards.
 *
 * Bare `JSContext` / macOS `jsc` lacks browser/Node globals such as `console`,
 * `queueMicrotask`, `performance`, `URL`, `process`, and `Buffer` unless the host
 * explicitly injects them. Guarding them here keeps the bundles self-contained.
 */
export const JSC_BANNER = `(() => {
  const g = globalThis;
  if (typeof g.console === "undefined") {
    const noop = () => {};
    g.console = { log: noop, warn: noop, error: noop, info: noop, debug: noop, time: noop, timeEnd: noop };
  }
  if (typeof g.performance === "undefined") {
    g.performance = { now: () => Date.now() };
  }
  if (typeof g.queueMicrotask === "undefined") {
    g.queueMicrotask = (fn) => { Promise.resolve().then(fn); };
  }
  if (typeof g.process === "undefined") {
    g.process = { env: { NODE_ENV: "production" }, cwd: () => "/", platform: "ios", argv: [], stdout: {} };
  } else if (!g.process.env) {
    g.process.env = { NODE_ENV: "production" };
  }
  if (typeof g.__dirname === "undefined") g.__dirname = "/";
  if (typeof g.__filename === "undefined") g.__filename = "/index.js";
  if (typeof g.URL === "undefined") {
    g.URL = class URL {
      constructor(input, base) {
        const raw = String(input ?? "");
        const full = base && !/^[a-zA-Z][a-zA-Z\\d+\\-.]*:/.test(raw)
          ? String(base).replace(/\\/[^/]*$/, "/") + raw.replace(/^\\//, "")
          : raw;
        const m = /^([a-zA-Z][a-zA-Z\\d+\\-.]*:)(\\/\\/([^/?#]*))?([^?#]*)(\\?[^#]*)?(#.*)?$/.exec(full);
        if (!m) throw new TypeError("Invalid URL: " + input);
        this.protocol = m[1];
        this.host = m[3] || "";
        this.hostname = this.host.split(":")[0] || "";
        this.port = this.host.split(":")[1] || "";
        this.pathname = m[4] || "/";
        this.search = m[5] || "";
        this.hash = m[6] || "";
        this.href = full;
      }
      toString() { return this.href; }
    };
  }
  if (typeof g.Buffer === "undefined") {
    const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    function utf8Encode(str) {
      const out = [];
      for (let i = 0; i < str.length; i++) {
        let c = str.charCodeAt(i);
        if (c < 0x80) {
          out.push(c);
        } else if (c < 0x800) {
          out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
        } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < str.length) {
          const c2 = str.charCodeAt(++i);
          const cp = 0x10000 + (((c & 0x3ff) << 10) | (c2 & 0x3ff));
          out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
        } else {
          out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
        }
      }
      return new Uint8Array(out);
    }
    function utf8Decode(bytes) {
      let s = "";
      for (let i = 0; i < bytes.length; ) {
        const b0 = bytes[i++];
        if (b0 < 0x80) {
          s += String.fromCharCode(b0);
        } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
          s += String.fromCharCode(((b0 & 0x1f) << 6) | (bytes[i++] & 0x3f));
        } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
          s += String.fromCharCode(((b0 & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f));
        } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
          const cp = ((b0 & 0x07) << 18) | ((bytes[i++] & 0x3f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f);
          const adj = cp - 0x10000;
          s += String.fromCharCode(0xd800 + (adj >> 10), 0xdc00 + (adj & 0x3ff));
        }
      }
      return s;
    }
    function toBase64(bytes) {
      let out = "";
      for (let i = 0; i < bytes.length; i += 3) {
        const a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0, c = i + 2 < bytes.length ? bytes[i + 2] : 0;
        const n = (a << 16) | (b << 8) | c;
        out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63]
          + (i + 1 < bytes.length ? B64[(n >> 6) & 63] : "=")
          + (i + 2 < bytes.length ? B64[n & 63] : "=");
      }
      return out;
    }
    function fromBase64(str) {
      const clean = str.replace(/[^A-Za-z0-9+/=]/g, "");
      const out = [];
      for (let i = 0; i < clean.length; i += 4) {
        const c0 = B64.indexOf(clean[i]), c1 = B64.indexOf(clean[i + 1]);
        const c2 = clean[i + 2] === "=" ? -1 : B64.indexOf(clean[i + 2]);
        const c3 = clean[i + 3] === "=" ? -1 : B64.indexOf(clean[i + 3]);
        if (c0 < 0 || c1 < 0) break;
        out.push((c0 << 2) | (c1 >> 4));
        if (c2 >= 0) out.push(((c1 & 15) << 4) | (c2 >> 2));
        if (c3 >= 0) out.push(((c2 & 3) << 6) | c3);
      }
      return new Uint8Array(out);
    }
    class BufferPolyfill extends Uint8Array {
      static from(v, encoding = "utf8") {
        if (typeof v === "string") {
          const enc = String(encoding).toLowerCase();
          if (enc === "base64") return new BufferPolyfill(fromBase64(v));
          return new BufferPolyfill(utf8Encode(v));
        }
        if (v instanceof ArrayBuffer) return new BufferPolyfill(v);
        if (ArrayBuffer.isView(v)) return new BufferPolyfill(v.buffer, v.byteOffset, v.byteLength);
        return new BufferPolyfill(v || 0);
      }
      static isBuffer(v) { return v instanceof Uint8Array; }
      toString(encoding = "utf8") {
        const enc = String(encoding).toLowerCase();
        if (enc === "base64") return toBase64(this);
        return utf8Decode(this);
      }
    }
    g.Buffer = BufferPolyfill;
  }
})();`;
