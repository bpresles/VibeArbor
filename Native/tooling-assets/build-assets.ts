import * as fs from "node:fs/promises";
import * as path from "node:path";
import type { BunPlugin } from "bun";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/ToolingRuntime");
const OUT_FILE = path.join(OUT_DIR, "node26-polyfills.js");
const MAX_BUNDLE_BYTES = 400 * 1024;

function createGuardPlugin(): BunPlugin {
  return {
    name: "vibearbor-tooling-assets-guard",
    setup(build) {
      build.onResolve(
        { filter: /^(node:|fs|path|child_process|crypto|http|https|net|tls|worker_threads|zlib)|\.(wasm|node)$/ },
        (args) => {
          throw new Error(`Forbidden runtime dependency in node26-polyfills.js: ${args.path}`);
        }
      );
    },
  };
}

async function main(): Promise<void> {
  await fs.mkdir(OUT_DIR, { recursive: true });

  const result = await Bun.build({
    entrypoints: [path.join(SCRIPT_DIR, "src/node26-polyfills.ts")],
    outdir: OUT_DIR,
    naming: "node26-polyfills.js",
    target: "browser",
    format: "iife",
    minify: true,
    sourcemap: "none",
    plugins: [createGuardPlugin()],
    define: {
      "process.env.NODE_ENV": JSON.stringify("production"),
    },
  });

  if (!result.success) {
    for (const log of result.logs) console.error(log);
    throw new Error("bun build failed for node26-polyfills.js");
  }

  await fs.chmod(OUT_FILE, 0o644);

  const [content, stat] = await Promise.all([
    fs.readFile(OUT_FILE, "utf8"),
    fs.stat(OUT_FILE),
  ]);

  if (stat.size === 0) {
    throw new Error("node26-polyfills.js is empty");
  }

  if (stat.size > MAX_BUNDLE_BYTES) {
    throw new Error(
      `node26-polyfills.js size (${stat.size} bytes) exceeds 400 KiB (${MAX_BUNDLE_BYTES} bytes) limit`
    );
  }

  const forbiddenPatterns: Array<[string, RegExp]> = [
    ["node:* import/require", /["']node:[^"']+["']/],
    [".node native addon", /['"][^'"]+\.node['"]/],
    [".wasm binary reference", /['"][^'"]+\.wasm['"]/],
  ];

  for (const [label, pattern] of forbiddenPatterns) {
    if (pattern.test(content)) {
      throw new Error(`node26-polyfills.js contains forbidden pattern (${label})`);
    }
  }

  console.log(
    `Built ToolingRuntime asset -> ${path.relative(REPO_ROOT, OUT_FILE)}: ${stat.size} bytes (${(
      stat.size / 1024
    ).toFixed(1)} KiB)`
  );
}

await main();
