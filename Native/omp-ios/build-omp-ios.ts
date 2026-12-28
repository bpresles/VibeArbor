import * as fs from "node:fs/promises";
import * as path from "node:path";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const VENDOR_ROOT = path.join(REPO_ROOT, "Native/vendor/oh-my-pi");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/OmpRuntime");
const WASM_SRC = path.join(VENDOR_ROOT, "packages/natives/native/pi_natives.wasm32-wasip1.wasm");
const SHIMS_DIR = path.join(SCRIPT_DIR, "shims");

const BUILTIN_SHIMS: Record<string, string> = {
	"node:util/types": "node-util-types.ts",
	"node:util": "node-util.ts",
	"node:path": "node-path.ts",
	"node:path/posix": "node-path.ts",
	"node:os": "node-os.ts",
	"node:perf_hooks": "node-perf-hooks.ts",
	"node:fs": "node-fs.ts",
	"node:fs/promises": "node-fs-promises.ts",
	"node:tty": "node-tty.ts",
	"node:events": "node-events.ts",
	"node:buffer": "node-buffer.ts",
	"node:crypto": "node-crypto.ts",
	"node:timers/promises": "node-timers-promises.ts",
	"node:async_hooks": "node-async-hooks.ts",
	"node:assert/strict": "bun-stubs.ts",
	"node:module": "bun-stubs.ts",
	"node:worker_threads": "bun-stubs.ts",
	"node:stream": "bun-stubs.ts",
	"node:zlib": "bun-stubs.ts",
	"node:tls": "bun-stubs.ts",
	"node:net": "bun-stubs.ts",
	"node:http": "bun-stubs.ts",
	"node:https": "bun-stubs.ts",
	"node:http2": "bun-stubs.ts",
	"bun": "bun-stubs.ts",
	"bun:jsc": "bun-stubs.ts",
	"bun:ffi": "bun-stubs.ts",
	"bun:sqlite": "bun-stubs.ts",
	"@opentelemetry/api": "bun-stubs.ts",
};

const WORKSPACE_MAP: Array<[string, string]> = [
	["@oh-my-pi/pi-natives/file-poll", path.join(VENDOR_ROOT, "packages/natives/native/file-poll.browser.js")],
	["@oh-my-pi/pi-natives/path", path.join(VENDOR_ROOT, "packages/natives/native/path.browser.js")],
	["@oh-my-pi/pi-natives/sqlite-locks", path.join(VENDOR_ROOT, "packages/natives/native/sqlite-locks.browser.js")],
	["@oh-my-pi/pi-natives/vcs", path.join(VENDOR_ROOT, "packages/natives/native/vcs.browser.js")],
	["@oh-my-pi/pi-natives/clipboard", path.join(VENDOR_ROOT, "packages/natives/native/clipboard.browser.js")],
	["@oh-my-pi/pi-natives/desktop", path.join(VENDOR_ROOT, "packages/natives/native/desktop.browser.js")],
	["@oh-my-pi/pi-natives/browser", path.join(SHIMS_DIR, "pi-natives-browser-wrapper.ts")],
	["@oh-my-pi/pi-natives", path.join(SHIMS_DIR, "pi-natives-browser-wrapper.ts")],
	["@oh-my-pi/pi-agent-core/", path.join(VENDOR_ROOT, "packages/agent/src/")],
	["@oh-my-pi/pi-agent-core", path.join(VENDOR_ROOT, "packages/agent/src/index.ts")],
	["@oh-my-pi/pi-tui/", path.join(VENDOR_ROOT, "packages/tui/src/")],
	["@oh-my-pi/pi-tui", path.join(VENDOR_ROOT, "packages/tui/src/index.ts")],
	["@oh-my-pi/pi-wire", path.join(VENDOR_ROOT, "packages/wire/src/index.ts")],
	["@oh-my-pi/omptype", path.join(VENDOR_ROOT, "packages/omptype/src/index.ts")],
	["@oh-my-pi/pi-utils/", path.join(VENDOR_ROOT, "packages/utils/src/")],
	["@oh-my-pi/pi-utils", path.join(VENDOR_ROOT, "packages/utils/src/index.ts")],
	["@oh-my-pi/pi-catalog/models", path.join(SHIMS_DIR, "pi-catalog-models-shim.ts")],
	["@oh-my-pi/pi-catalog/", path.join(VENDOR_ROOT, "packages/catalog/src/")],
	["@oh-my-pi/pi-catalog", path.join(VENDOR_ROOT, "packages/catalog/src/index.ts")],
	["@oh-my-pi/pi-ai/", path.join(VENDOR_ROOT, "packages/ai/src/")],
	["@oh-my-pi/pi-ai", path.join(SHIMS_DIR, "pi-ai-barrel-shim.ts")],
];

const resolvePlugin: Bun.BunPlugin = {
	name: "omp-ios-resolve",
	setup(build) {
		for (const [spec, file] of Object.entries(BUILTIN_SHIMS)) {
			const escaped = spec.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
			build.onResolve({ filter: new RegExp(`^${escaped}$`) }, () => ({
				path: path.join(SHIMS_DIR, file),
			}));
		}

		// Force .browser.js siblings inside packages/natives/native/ so zero Node bindings leak in.
		build.onResolve({ filter: /^@oh-my-pi\// }, async args => {
			for (const [prefix, target] of WORKSPACE_MAP) {
				if (prefix.endsWith("/") && args.path.startsWith(prefix)) {
					const rest = args.path.slice(prefix.length);
					const base = path.join(target, rest);
					for (const candidate of [base, `${base}.ts`, `${base}.js`, path.join(base, "index.ts"), path.join(base, "index.js")]) {
						if (await Bun.file(candidate).exists()) {
							return { path: candidate };
						}
					}
				} else if (args.path === prefix) {
					return { path: target };
				}
			}
			return undefined;
		});
	},
};

const INDEX_HTML = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'self' vibearbor-omp:; script-src 'self' vibearbor-omp: 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; connect-src 'self' vibearbor-omp:; img-src 'none'; font-src 'none'; frame-src 'none'; object-src 'none';">
<title>VibeArbor Oh My Pi Runtime</title>
</head>
<body>
<script type="module" src="vibearbor-omp://local/omp-ios.bundle.js"></script>
</body>
</html>
`;

async function main() {
	await fs.mkdir(OUT_DIR, { recursive: true });

	const skipWasm = process.argv.includes("--skip-wasm");
	if (!skipWasm) {
		const wasmExists = await Bun.file(WASM_SRC).exists();
		if (!wasmExists) {
			throw new Error(`Missing ${WASM_SRC}. Run: (cd Native/vendor/oh-my-pi && bun --cwd=packages/natives run build:wasm --no-opt)`);
		}
		await fs.copyFile(WASM_SRC, path.join(OUT_DIR, "pi_natives.wasm32-wasip1.wasm"));
	}

const RUNTIME_BANNER = `(() => {
  const g = globalThis;
  const postErr = (kind, err) => {
    try {
      const msg = err ? String((err.message || err) + (err.stack ? "\\n" + err.stack : "")) : "unknown";
      g.webkit?.messageHandlers?.vaOmp?.postMessage?.({ type: "runtime.error", kind, message: msg });
    } catch {}
  };
  if (typeof g.addEventListener === "function") {
    g.addEventListener("error", e => postErr("error", e.error || e.message));
    g.addEventListener("unhandledrejection", e => postErr("unhandledrejection", e.reason));
  }
  if (!g.process) {
    g.process = {
      env: {}, argv: ["omp"], execArgv: [], platform: "ios", arch: "arm64", pid: 1,
      version: "v22.0.0", versions: { node: "22.0.0", bun: "1.5.0" },
      cwd: () => "/workspace", nextTick: fn => queueMicrotask(fn),
      stdout: { isTTY: true, columns: 80, rows: 24, write() { return true; } },
      stderr: { isTTY: true, columns: 80, rows: 24, write() { return true; } },
      stdin: { isTTY: true },
      on() { return this; }, off() { return this; }, once() { return this; },
      removeListener() { return this; }, emit() { return false; }, exit() {},
    };
  }
  if (!g.Bun) {
    g.Bun = {
      version: "1.5.0", revision: "ios-b2", env: {}, argv: ["omp"], main: "", isMainThread: true,
      sleep: ms => new Promise(r => setTimeout(r, ms)),
      stripANSI: s => String(s ?? "").replace(/\\x1b\\[[0-9;]*[A-Za-z]/g, ""),
      deepEquals: (a, b) => JSON.stringify(a) === JSON.stringify(b),
      randomUUIDv7: () => g.crypto?.randomUUID?.() ?? String(Date.now()),
      hash: s => { let h = 0; const str = String(s ?? ""); for (let i = 0; i < str.length; i++) h = ((h << 5) - h + str.charCodeAt(i)) | 0; return h >>> 0; },
      file: () => ({ exists: async () => false, text: async () => "", json: async () => ({}), size: 0 }),
      write: async () => 0,
      spawn: () => { throw new Error("Bun.spawn disabled on iPadOS"); },
      which: () => null,
      semver: { satisfies: () => true, order: () => 0 },
      color: (val, fmt) => {
        if (typeof val !== "string") return null;
        const s = val.trim();
        let hex = null;
        const m6 = /^#([0-9a-f]{6})$/i.exec(s);
        const m3 = /^#([0-9a-f]{3})$/i.exec(s);
        const mr = /^rgba?\\(\\s*(\\d+)\\s*,\\s*(\\d+)\\s*,\\s*(\\d+)/i.exec(s);
        if (m6) hex = "#" + m6[1].toLowerCase();
        else if (m3) hex = "#" + m3[1].split("").map(c => c + c).join("").toLowerCase();
        else if (mr) {
          const toH = x => Math.max(0, Math.min(255, Number(x))).toString(16).padStart(2, "0");
          hex = "#" + toH(mr[1]) + toH(mr[2]) + toH(mr[3]);
        }
        if (!hex) return null;
        if (fmt === "hex" || !fmt) return hex;
        const r = parseInt(hex.slice(1,3),16), gc = parseInt(hex.slice(3,5),16), b = parseInt(hex.slice(5,7),16);
        if (fmt === "ansi-16m") return "\\x1b[38;2;" + r + ";" + gc + ";" + b + "m";
        if (fmt === "ansi-256") {
          if (r === gc && gc === b) {
            if (r < 8) return "\\x1b[38;5;16m";
            if (r > 248) return "\\x1b[38;5;231m";
            return "\\x1b[38;5;" + (Math.round(((r - 8) / 247) * 24) + 232) + "m";
          }
          const idx = 16 + 36 * Math.round(r / 255 * 5) + 6 * Math.round(gc / 255 * 5) + Math.round(b / 255 * 5);
          return "\\x1b[38;5;" + idx + "m";
        }
        if (fmt === "[rgb]" || fmt === "array") return [r, gc, b];
        if (fmt === "{rgb}" || fmt === "object") return { r, g: gc, b };
        if (fmt === "number") return parseInt(hex.slice(1), 16);
        return hex;
      },
      JSONL: { parse: s => String(s ?? "").split(/\\r?\\n/).filter(Boolean).map(l => JSON.parse(l)) },
      CryptoHasher: class { update() { return this; } digest() { return ""; } },
      SHA: { hash: () => new Uint8Array(32) },
      gunzipSync: x => x,
      Image: class {},
      peek: v => v,
      nanoseconds: () => Math.floor((g.performance?.now?.() ?? Date.now()) * 1e6),
      stringWidth: s => String(s ?? "").length,
      escapeHTML: s => String(s ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;"),
    };
  }
  if (!g.Buffer) {
    const enc = new TextEncoder(), dec = new TextDecoder();
    class B extends Uint8Array {
      static from(v, encoding = "utf8") {
        if (typeof v === "string") {
          const e = String(encoding).toLowerCase();
          if (e === "base64") {
            const bin = atob(v); const u = new B(bin.length);
            for (let i = 0; i < bin.length; i++) u[i] = bin.charCodeAt(i);
            return u;
          }
          if (e === "hex") {
            const clean = v.length % 2 === 0 ? v : "0" + v;
            const u = new B(clean.length / 2);
            for (let i = 0; i < u.length; i++) u[i] = Number.parseInt(clean.slice(i * 2, i * 2 + 2), 16);
            return u;
          }
          return new B(enc.encode(v));
        }
        if (v instanceof ArrayBuffer) return new B(v);
        if (ArrayBuffer.isView(v)) return new B(v.buffer, v.byteOffset, v.byteLength);
        return new B(v || 0);
      }
      static alloc(n, fill = 0) { const b = new B(n); if (fill) b.fill(fill); return b; }
      static allocUnsafe(n) { return new B(n); }
      static concat(list) { const total = list.reduce((s, x) => s + x.byteLength, 0); const o = new B(total); let p = 0; for (const x of list) { o.set(x, p); p += x.byteLength; } return o; }
      static byteLength(v, encoding = "utf8") { return typeof v === "string" ? B.from(v, encoding).byteLength : v.byteLength; }
      static isBuffer(v) { return v instanceof Uint8Array; }
      toString(encoding = "utf8") {
        const e = String(encoding).toLowerCase();
        if (e === "base64") { let s = ""; for (let i = 0; i < this.length; i++) s += String.fromCharCode(this[i]); return btoa(s); }
        if (e === "hex") { let s = ""; for (let i = 0; i < this.length; i++) s += this[i].toString(16).padStart(2, "0"); return s; }
        return dec.decode(this);
      }
    }
    g.Buffer = B;
  }
})();`;

const result = await Bun.build({
		entrypoints: [path.join(SCRIPT_DIR, "src/omp-runtime.ts")],
		outdir: OUT_DIR,
		naming: "omp-ios.bundle.js",
		target: "browser",
		format: "esm",
		minify: true,
		sourcemap: "none",
		banner: RUNTIME_BANNER,
		plugins: [resolvePlugin],
		define: {
			"process.env.NODE_ENV": JSON.stringify("production"),
			"process.env": JSON.stringify({}),
		},
	});

	if (!result.success) {
		for (const log of result.logs) console.error(log);
		throw new Error("bun build failed for omp-ios.bundle.js");
	}

	await fs.writeFile(path.join(OUT_DIR, "index.html"), INDEX_HTML, "utf8");

	const files = skipWasm ? ["index.html", "omp-ios.bundle.js"] : ["index.html", "omp-ios.bundle.js", "pi_natives.wasm32-wasip1.wasm"];
	for (const file of files) {
		const stat = await fs.stat(path.join(OUT_DIR, file));
		console.log(`  ${file}: ${(stat.size / 1024).toFixed(1)} KiB (${stat.size} bytes)`);
	}
	console.log(`Built OmpRuntime -> ${path.relative(REPO_ROOT, OUT_DIR)}`);
}

await main();
