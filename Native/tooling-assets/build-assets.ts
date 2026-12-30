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
];

function createGuardPlugin(assetName: string): BunPlugin {
  return {
    name: `vibearbor-tooling-assets-guard-${assetName}`,
    setup(build) {
      build.onResolve({ filter: /^util$/ }, () => ({
        path: "util",
        namespace: "vibearbor-pure-shim",
      }));
      build.onLoad({ filter: /^util$/, namespace: "vibearbor-pure-shim" }, () => ({
        contents: `
          const custom = Symbol.for("nodejs.util.promisify.custom");
          export const promisify = Object.assign(function promisify() {}, { custom });
          export default { promisify };
        `,
        loader: "js",
      }));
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
    ["node:* import/require", /["']node:[^"']+["']/],
    [".node native addon", /['"][^'"]+\.node['"]/],
    [".wasm binary reference", /['"][^'"]+\.wasm['"]/],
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
