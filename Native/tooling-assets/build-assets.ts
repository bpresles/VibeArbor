import * as fs from "node:fs/promises";
import * as path from "node:path";
import type { BunPlugin } from "bun";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/ToolingRuntime");

interface AssetSpec {
  entrypoint: string;
  outName: string;
  maxBytes: number;
}

const ASSETS: AssetSpec[] = [
  {
    entrypoint: path.join(SCRIPT_DIR, "src/node26-polyfills.ts"),
    outName: "node26-polyfills.js",
    maxBytes: 400 * 1024,
  },
  {
    entrypoint: path.join(SCRIPT_DIR, "src/test-runtime.ts"),
    outName: "test-runtime.js",
    maxBytes: 6 * 1024 * 1024,
  },
  {
    entrypoint: path.join(SCRIPT_DIR, "src/prettier-standalone.ts"),
    outName: "prettier-standalone.js",
    maxBytes: 12 * 1024 * 1024,
  },
  {
    entrypoint: path.join(SCRIPT_DIR, "src/eslint-standalone.ts"),
    outName: "eslint-standalone.js",
    maxBytes: 12 * 1024 * 1024,
  },
];

function createGuardPlugin(assetName: string): BunPlugin {
  const allowEslintPureShims = assetName === "eslint-standalone.js";
  return {
    name: `vibearbor-tooling-assets-guard-${assetName}`,
    setup(build) {
      build.onResolve({ filter: /^(node:)?util$/ }, () => ({
        path: "util",
        namespace: "vibearbor-pure-shim",
      }));
      build.onLoad({ filter: /^util$/, namespace: "vibearbor-pure-shim" }, () => ({
        contents: `
          const custom = Symbol.for("nodejs.util.promisify.custom");
          export const promisify = Object.assign(function promisify() {}, { custom });
          export function deprecate(fn) { return fn; }
          export function inherits(ctor, superCtor) {
            if (ctor && superCtor) {
              ctor.super_ = superCtor;
              Object.setPrototypeOf(ctor.prototype, superCtor.prototype);
            }
          }
          export function inspect(v) { return String(v); }
          export function format(f, ...args) { return [f, ...args].map(String).join(" "); }
          export default { promisify, deprecate, inherits, inspect, format };
        `,
        loader: "js",
      }));

      if (allowEslintPureShims) {
        build.onResolve({ filter: /^(node:)?path$/ }, () => ({
          path: "path",
          namespace: "vibearbor-pure-shim",
        }));
        build.onLoad({ filter: /^path$/, namespace: "vibearbor-pure-shim" }, () => ({
          contents: `
            export const sep = "/";
            export const delimiter = ":";
            function normalizeSegments(parts, allowAboveRoot) {
              const res = [];
              for (const p of parts) {
                if (!p || p === ".") continue;
                if (p === "..") {
                  if (res.length && res[res.length - 1] !== "..") res.pop();
                  else if (allowAboveRoot) res.push("..");
                } else {
                  res.push(p);
                }
              }
              return res;
            }
            export function isAbsolute(p) { return typeof p === "string" && p.startsWith("/"); }
            export function normalize(p) {
              if (!p) return ".";
              const abs = p.startsWith("/");
              const trailing = p.endsWith("/");
              const segs = normalizeSegments(p.split("/"), !abs);
              let out = segs.join("/");
              if (!out && !abs) out = ".";
              if (out && trailing) out += "/";
              return abs ? "/" + out : out;
            }
            export function join(...args) {
              const joined = args.filter((a) => typeof a === "string" && a.length > 0).join("/");
              return joined ? normalize(joined) : ".";
            }
            export function resolve(...args) {
              let resolved = "";
              let abs = false;
              for (let i = args.length - 1; i >= 0 && !abs; i--) {
                const p = args[i];
                if (typeof p !== "string" || !p) continue;
                resolved = p + (resolved ? "/" + resolved : "");
                abs = p.startsWith("/");
              }
              const segs = normalizeSegments(resolved.split("/"), !abs);
              return (abs ? "/" : "/") + segs.join("/");
            }
            export function dirname(p) {
              if (!p) return ".";
              const idx = p.lastIndexOf("/");
              if (idx < 0) return ".";
              if (idx === 0) return "/";
              return p.slice(0, idx);
            }
            export function basename(p, ext) {
              if (!p) return "";
              const cleaned = p.endsWith("/") && p.length > 1 ? p.slice(0, -1) : p;
              const idx = cleaned.lastIndexOf("/");
              let base = idx >= 0 ? cleaned.slice(idx + 1) : cleaned;
              if (ext && base.endsWith(ext)) base = base.slice(0, base.length - ext.length);
              return base;
            }
            export function extname(p) {
              const base = basename(p);
              const dot = base.lastIndexOf(".");
              if (dot <= 0) return "";
              return base.slice(dot);
            }
            export function relative(from, to) {
              const fromParts = resolve(from).split("/").filter(Boolean);
              const toParts = resolve(to).split("/").filter(Boolean);
              let common = 0;
              while (common < fromParts.length && common < toParts.length && fromParts[common] === toParts[common]) {
                common++;
              }
              const up = new Array(fromParts.length - common).fill("..");
              return [...up, ...toParts.slice(common)].join("/");
            }
            export function parse(p) {
              const dir = dirname(p);
              const base = basename(p);
              const ext = extname(p);
              const name = ext ? base.slice(0, base.length - ext.length) : base;
              return { root: isAbsolute(p) ? "/" : "", dir, base, ext, name };
            }
            export function format(obj) {
              const dir = obj.dir || obj.root || "";
              const base = obj.base || ((obj.name || "") + (obj.ext || ""));
              if (!dir) return base;
              return dir === "/" ? "/" + base : dir + "/" + base;
            }
            const posix = { sep, delimiter, isAbsolute, normalize, join, resolve, dirname, basename, extname, relative, parse, format };
            posix.posix = posix;
            export { posix };
            export default posix;
          `,
          loader: "js",
        }));

        build.onResolve({ filter: /^(node:)?fs$/ }, () => ({
          path: "fs",
          namespace: "vibearbor-pure-shim",
        }));
        build.onLoad({ filter: /^fs$/, namespace: "vibearbor-pure-shim" }, () => ({
          contents: `
            function unsupported() { throw new Error("fs is unavailable in standalone ESLint browser bundle"); }
            export const readFileSync = unsupported;
            export const statSync = unsupported;
            export const existsSync = () => false;
            export default { readFileSync, statSync, existsSync };
          `,
          loader: "js",
        }));
      }

      build.onResolve(
        {
          filter:
            /^(node:|fs|path|child_process|crypto|http|https|net|tls|worker_threads|zlib|os|vm|url|stream|events|buffer|assert)|\.(wasm|node)$/,
        },
        (args) => {
          throw new Error(
            `Forbidden runtime dependency in ${assetName}: ${args.path} (from ${args.importer})`
          );
        }
      );
    },
  };
}

async function buildAsset(spec: AssetSpec): Promise<void> {
  const outFile = path.join(OUT_DIR, spec.outName);
  const result = await Bun.build({
    entrypoints: [spec.entrypoint],
    outdir: OUT_DIR,
    naming: spec.outName,
    target: "browser",
    format: "iife",
    minify: true,
    sourcemap: "none",
    plugins: [createGuardPlugin(spec.outName)],
    define: {
      "process.env.NODE_ENV": JSON.stringify("production"),
    },
  });

  if (!result.success) {
    for (const log of result.logs) console.error(log);
    throw new Error(`bun build failed for ${spec.outName}`);
  }

  await fs.chmod(outFile, 0o644);

  const [content, stat] = await Promise.all([
    fs.readFile(outFile, "utf8"),
    fs.stat(outFile),
  ]);

  if (stat.size === 0) {
    throw new Error(`${spec.outName} is empty`);
  }

  if (stat.size > spec.maxBytes) {
    throw new Error(
      `${spec.outName} size (${stat.size} bytes) exceeds limit (${spec.maxBytes} bytes)`
    );
  }

  const forbiddenPatterns: Array<[string, RegExp]> = [
    ["node:* import/require", /(?:require\s*\(|from\s+|import\s+)["']node:[^"']+["']/],
    [".node native addon", /(?:require\s*\(|from\s+|import\s+)['"][^'"]+\.node['"]/],
    [".wasm binary reference", /(?:require\s*\(|from\s+|import\s+)['"][^'"]+\.wasm['"]/],
  ];

  for (const [label, pattern] of forbiddenPatterns) {
    if (pattern.test(content)) {
      throw new Error(`${spec.outName} contains forbidden pattern (${label})`);
    }
  }

  console.log(
    `Built ToolingRuntime asset -> ${path.relative(REPO_ROOT, outFile)}: ${stat.size} bytes (${(
      stat.size / 1024
    ).toFixed(1)} KiB)`
  );
}

async function main(): Promise<void> {
  await fs.mkdir(OUT_DIR, { recursive: true });
  for (const spec of ASSETS) {
    await buildAsset(spec);
  }
}

await main();
