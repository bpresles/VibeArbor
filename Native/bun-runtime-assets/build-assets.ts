import * as fs from "node:fs/promises";
import * as path from "node:path";
import type { BunPlugin } from "bun";
import { JSC_BANNER } from "./src/jsc-banner.ts";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/BunRuntime");
const NODE_MODULES = path.join(SCRIPT_DIR, "node_modules");

function createV4Plugin(embeddedCss: Record<string, string>): BunPlugin {
  return {
    name: "vibearbor-tailwind-v4-plugin",
    setup(build) {
      build.onResolve({ filter: /^virtual:tailwind-v4-css$/ }, () => ({
        path: "virtual:tailwind-v4-css",
        namespace: "v4-virtual",
      }));

      build.onLoad({ filter: /.*/, namespace: "v4-virtual" }, () => ({
        contents: `export const EMBEDDED_TAILWIND_V4_CSS = ${JSON.stringify(embeddedCss)};`,
        loader: "js",
      }));

      // Guard against accidental native/Node dependencies in v4 bundle.
      build.onResolve({ filter: /^(node:|fs|path|child_process|@tailwindcss\/oxide)|\.(wasm|node)$/ }, (args) => {
        throw new Error(`Forbidden runtime dependency in tailwind-v4-compiler.js: ${args.path}`);
      });
    },
  };
}

function createV3ShimPlugin(preflightCss: string): BunPlugin {
  const SHIMS: Record<string, string> = {
    fs: `
      const PREFLIGHT_CSS = ${JSON.stringify(preflightCss)};
      function enoent(p) {
        const err = new Error("ENOENT: no such file or directory, open '" + p + "'");
        err.code = "ENOENT";
        return err;
      }
      export function readFileSync(p) {
        const s = String(p ?? "");
        if (s.endsWith("preflight.css")) return PREFLIGHT_CSS;
        throw enoent(s);
      }
      export function existsSync(p) {
        return String(p ?? "").endsWith("preflight.css");
      }
      export function accessSync(p) {
        if (!existsSync(p)) throw enoent(p);
      }
      export function statSync() { return undefined; }
      export function realpathSync(p) { return String(p ?? ""); }
      export const promises = {
        async readFile(p) { return readFileSync(p); },
      };
      export default { readFileSync, existsSync, accessSync, statSync, realpathSync, promises };
    `,
    path: `
      export const sep = "/";
      export const delimiter = ":";
      export function isAbsolute(p) { return String(p ?? "").startsWith("/"); }
      export function normalize(p) {
        const parts = String(p ?? "").split("/");
        const out = [];
        const abs = parts[0] === "";
        for (const part of parts) {
          if (!part || part === ".") continue;
          if (part === "..") { if (out.length && out[out.length - 1] !== "..") out.pop(); else if (!abs) out.push(".."); }
          else out.push(part);
        }
        return (abs ? "/" : "") + out.join("/") || (abs ? "/" : ".");
      }
      export function join(...args) {
        return normalize(args.filter((a) => a != null && a !== "").join("/"));
      }
      export function resolve(...args) {
        let out = "";
        for (let i = args.length - 1; i >= 0; i--) {
          const p = String(args[i] ?? "");
          if (!p) continue;
          out = out ? p + "/" + out : p;
          if (p.startsWith("/")) break;
        }
        if (!out.startsWith("/")) out = "/" + out;
        return normalize(out);
      }
      export function dirname(p) {
        const s = String(p ?? "");
        const idx = s.lastIndexOf("/");
        if (idx < 0) return ".";
        if (idx === 0) return "/";
        return s.slice(0, idx);
      }
      export function basename(p, ext) {
        const s = String(p ?? "");
        const idx = s.lastIndexOf("/");
        let base = idx >= 0 ? s.slice(idx + 1) : s;
        if (ext && base.endsWith(ext)) base = base.slice(0, -ext.length);
        return base;
      }
      export function extname(p) {
        const base = basename(p);
        const idx = base.lastIndexOf(".");
        return idx > 0 ? base.slice(idx) : "";
      }
      export function relative(from, to) {
        const a = resolve(from).split("/").filter(Boolean);
        const b = resolve(to).split("/").filter(Boolean);
        let i = 0;
        while (i < a.length && i < b.length && a[i] === b[i]) i++;
        return [...Array(a.length - i).fill(".."), ...b.slice(i)].join("/") || ".";
      }
      export const posix = { sep, delimiter, isAbsolute, normalize, join, resolve, dirname, basename, extname, relative };
      export default posix;
    `,
    url: `
      export function parse(u) {
        const s = String(u ?? "");
        const hashIdx = s.indexOf("#");
        const hash = hashIdx >= 0 ? s.slice(hashIdx) : null;
        const withoutHash = hashIdx >= 0 ? s.slice(0, hashIdx) : s;
        const searchIdx = withoutHash.indexOf("?");
        const search = searchIdx >= 0 ? withoutHash.slice(searchIdx) : null;
        return { href: s, pathname: searchIdx >= 0 ? withoutHash.slice(0, searchIdx) : withoutHash, search, hash };
      }
      export function fileURLToPath(u) {
        return String(u ?? "").replace(/^file:\\/\\//, "");
      }
      export function pathToFileURL(p) {
        const s = String(p ?? "");
        return new URL("file://" + (s.startsWith("/") ? s : "/" + s));
      }
      export default { parse, fileURLToPath, pathToFileURL };
    `,
    crypto: `
      function fnv1a(str) {
        let h = 2166136261;
        for (let i = 0; i < str.length; i++) {
          h ^= str.charCodeAt(i);
          h = Math.imul(h, 16777619);
        }
        return (h >>> 0).toString(16).padStart(8, "0");
      }
      export function createHash() {
        let acc = "";
        return {
          update(v) { acc += String(v ?? ""); return this; },
          digest() { return fnv1a(acc); },
        };
      }
      export default { createHash };
    `,
    "fast-glob": `
      const fg = {
        generateTasks() { return []; },
        sync() { return []; },
        async async() { return []; },
        escapePath(p) { return String(p ?? ""); },
      };
      export const generateTasks = fg.generateTasks;
      export const sync = fg.sync;
      export const escapePath = fg.escapePath;
      export default fg;
    `,
    micromatch: `
      const mm = {
        matcher() { return () => false; },
        isMatch() { return false; },
      };
      export const matcher = mm.matcher;
      export const isMatch = mm.isMatch;
      export default mm;
    `,
    "glob-parent": `
      export default function globParent(p) { return String(p ?? ""); }
    `,
    chokidar: `
      export function watch() { return { on() { return this; }, async close() {} }; }
      export default { watch };
    `,
    jiti: `
      export default function createJiti() {
        return function load() { return {}; };
      }
    `,
    sucrase: `
      export function transform(code) { return { code: String(code ?? "") }; }
      export default { transform };
    `,
    lilconfig: `
      export function lilconfig() { return { async search() { return null; }, async load() { return null; } }; }
      export function lilconfigSync() { return { search() { return null; }, load() { return null; } }; }
      export default { lilconfig, lilconfigSync };
    `,
    resolve: `
      export function sync(id) { return String(id ?? ""); }
      export default { sync };
    `,
    picocolors: `
      const id = (s) => String(s ?? "");
      const pc = {
        isColorSupported: false,
        reset: id, bold: id, dim: id, italic: id, underline: id, inverse: id, hidden: id, strikethrough: id,
        black: id, red: id, green: id, yellow: id, blue: id, magenta: id, cyan: id, white: id, gray: id,
        bgBlack: id, bgRed: id, bgGreen: id, bgYellow: id, bgBlue: id, bgMagenta: id, bgCyan: id, bgWhite: id,
      };
      export default pc;
    `,
    "postcss-load-config": `
      export default async function postcssrc() { return { plugins: [], options: {} }; }
    `,
    "postcss-import": `
      export default function postcssImport() { return { postcssPlugin: "postcss-import-noop" }; }
    `,
    tty: `export function isatty() { return false; } export default { isatty };`,
    os: `export function platform() { return "ios"; } export const EOL = "\\n"; export default { platform, EOL };`,
    util: `export function deprecate(fn) { return fn; } export default { deprecate };`,
    module: `export function createRequire() { return () => ({}); } export default { createRequire };`,
    v8: `export default {};`,
    vm: `export default {};`,
    assert: `export default function assert(v, m) { if (!v) throw new Error(m || "AssertionError"); }`,
  };

  const SHIM_ALIAS: Record<string, string> = {
    "node:fs": "fs",
    "fs/promises": "fs",
    "node:fs/promises": "fs",
    "node:path": "path",
    "path/posix": "path",
    "node:path/posix": "path",
    "node:url": "url",
    "node:crypto": "crypto",
    "node:tty": "tty",
    "node:os": "os",
    "node:util": "util",
    "node:module": "module",
    "node:v8": "v8",
    "node:vm": "vm",
    "node:assert": "assert",
  };

  const SHIM_PREFIXES = ["jiti/", "sucrase/", "fast-glob/", "chokidar/", "lilconfig/", "micromatch/", "resolve/"];

  return {
    name: "vibearbor-tailwind-v3-shims",
    setup(build) {
      build.onResolve({ filter: /\.(wasm|node)$|@tailwindcss\/oxide/ }, (args) => {
        throw new Error(`Forbidden native dependency in tailwind-v3-compiler.js: ${args.path}`);
      });

      build.onResolve({ filter: /.*/ }, (args) => {
        const key = SHIM_ALIAS[args.path] ?? args.path;
        if (Object.prototype.hasOwnProperty.call(SHIMS, key)) {
          return { path: key, namespace: "v3-shim" };
        }
        for (const prefix of SHIM_PREFIXES) {
          if (key.startsWith(prefix)) {
            return { path: prefix.slice(0, -1), namespace: "v3-shim" };
          }
        }
        return undefined;
      });

      build.onLoad({ filter: /.*/, namespace: "v3-shim" }, (args) => ({
        contents: SHIMS[args.path] ?? "export default {};",
        loader: "js",
      }));
    },
  };
}

async function assertCleanBundle(filePath: string, name: string): Promise<number> {
  const content = await fs.readFile(filePath, "utf8");
  const stat = await fs.stat(filePath);
  if (stat.size === 0) {
    throw new Error(`${name} is empty`);
  }

  const forbiddenPatterns: Array<[string, RegExp]> = [
    ["@tailwindcss/oxide", /@tailwindcss\/oxide/],
    ["require(\"fs\")", /require\(\s*["'](?:node:)?fs["']\s*\)/],
    ["require(\"child_process\")", /require\(\s*["'](?:node:)?child_process["']\s*\)/],
    [".node native addon", /['"][^'"]+\.node['"]/],
    [".wasm binary reference", /['"][^'"]+\.wasm['"]/],
  ];

  for (const [label, pattern] of forbiddenPatterns) {
    if (pattern.test(content)) {
      throw new Error(`${name} contains forbidden pattern (${label})`);
    }
  }
  return stat.size;
}

async function buildBundle(config: Parameters<typeof Bun.build>[0], label: string): Promise<number> {
  const result = await Bun.build(config);
  if (!result.success) {
    for (const log of result.logs) console.error(log);
    throw new Error(`bun build failed for ${label}`);
  }
  const outPath = path.join(config.outdir!, String(config.naming));
  return assertCleanBundle(outPath, label);
}

async function main(): Promise<void> {
  await fs.mkdir(OUT_DIR, { recursive: true });

  const tw4Dir = path.join(NODE_MODULES, "tailwindcss");
  const tw3Dir = path.join(NODE_MODULES, "tailwindcss-v3");
  const [indexCss, themeCss, preflightCssV4, utilitiesCss, preflightCssV3, tw4PkgRaw, tw3PkgRaw] = await Promise.all([
    fs.readFile(path.join(tw4Dir, "index.css"), "utf8"),
    fs.readFile(path.join(tw4Dir, "theme.css"), "utf8"),
    fs.readFile(path.join(tw4Dir, "preflight.css"), "utf8"),
    fs.readFile(path.join(tw4Dir, "utilities.css"), "utf8"),
    fs.readFile(path.join(tw3Dir, "lib/css/preflight.css"), "utf8"),
    fs.readFile(path.join(tw4Dir, "package.json"), "utf8"),
    fs.readFile(path.join(tw3Dir, "package.json"), "utf8"),
  ]);
  const tw4Version = String((JSON.parse(tw4PkgRaw) as { version: string }).version);
  const tw3Version = String((JSON.parse(tw3PkgRaw) as { version: string }).version);

  const embeddedV4Css: Record<string, string> = {
    "tailwindcss": indexCss,
    "tailwindcss/index": indexCss,
    "tailwindcss/index.css": indexCss,
    "tailwindcss/theme": themeCss,
    "tailwindcss/theme.css": themeCss,
    "tailwindcss/preflight": preflightCssV4,
    "tailwindcss/preflight.css": preflightCssV4,
    "tailwindcss/utilities": utilitiesCss,
    "tailwindcss/utilities.css": utilitiesCss,
  };

  const v4Size = await buildBundle(
    {
      entrypoints: [path.join(SCRIPT_DIR, "src/tailwind-v4-entry.ts")],
      outdir: OUT_DIR,
      naming: "tailwind-v4-compiler.js",
      target: "browser",
      format: "iife",
      minify: true,
      sourcemap: "none",
      banner: JSC_BANNER,
      plugins: [createV4Plugin(embeddedV4Css)],
      define: {
        "process.env.NODE_ENV": JSON.stringify("production"),
        "__TAILWIND_V4_VERSION__": JSON.stringify(tw4Version),
      },
    },
    "tailwind-v4-compiler.js"
  );

  const v3Size = await buildBundle(
    {
      entrypoints: [path.join(SCRIPT_DIR, "src/tailwind-v3-entry.ts")],
      outdir: OUT_DIR,
      naming: "tailwind-v3-compiler.js",
      target: "browser",
      format: "iife",
      minify: true,
      sourcemap: "none",
      banner: JSC_BANNER,
      plugins: [createV3ShimPlugin(preflightCssV3)],
      define: {
        "process.env.NODE_ENV": JSON.stringify("production"),
        "process.env.JEST_WORKER_ID": "undefined",
        "process.env.DEBUG": "undefined",
        "process.env.ROLLUP_WATCH": "undefined",
        "process.env.LANG": "undefined",
        "__TAILWIND_V3_VERSION__": JSON.stringify(tw3Version),
      },
    },
    "tailwind-v3-compiler.js"
  );

  const viteClientSize = await buildBundle(
    {
      entrypoints: [path.join(SCRIPT_DIR, "src/vite-client-entry.ts")],
      outdir: OUT_DIR,
      naming: "vite-client.js",
      target: "browser",
      format: "iife",
      minify: true,
      sourcemap: "none",
    },
    "vite-client.js"
  );

  const outputs: Array<[string, number]> = [
    ["tailwind-v4-compiler.js", v4Size],
    ["tailwind-v3-compiler.js", v3Size],
    ["vite-client.js", viteClientSize],
  ];

  console.log(`Built BunRuntime assets -> ${path.relative(REPO_ROOT, OUT_DIR)}`);
  for (const [name, bytes] of outputs) {
    console.log(`  ${name}: ${bytes} bytes (${(bytes / 1024).toFixed(1)} KiB)`);
  }
}

await main();
