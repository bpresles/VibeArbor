import * as fs from "node:fs/promises";
import { createRequire } from "node:module";
import * as path from "node:path";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const VENDOR_ROOT = path.join(REPO_ROOT, "Native/vendor/oh-my-pi");
const STATS_CLIENT_DIR = path.join(VENDOR_ROOT, "packages/stats/src/client");
const UTILS_SRC_DIR = path.join(VENDOR_ROOT, "packages/utils/src");
const VENDOR_NODE_MODULES = path.join(VENDOR_ROOT, "node_modules");
const OUT_DIR = path.join(REPO_ROOT, "Packages/VibeArborCore/Sources/VibeArborCore/OmpStats/Resources");

const vendorRequire = createRequire(path.join(VENDOR_ROOT, "package.json"));

async function resolveTargetFile(base: string): Promise<string | null> {
	for (const candidate of [
		base,
		`${base}.ts`,
		`${base}.tsx`,
		`${base}.js`,
		`${base}.jsx`,
		path.join(base, "index.ts"),
		path.join(base, "index.tsx"),
		path.join(base, "index.js"),
	]) {
		if (await Bun.file(candidate).exists()) {
			return candidate;
		}
	}
	return null;
}

const resolvePlugin: Bun.BunPlugin = {
	name: "omp-stats-client-resolve",
	setup(build) {
		build.onResolve({ filter: /^@oh-my-pi\/pi-utils(\/.*)?$/ }, async args => {
			if (args.path === "@oh-my-pi/pi-utils") {
				return { path: path.join(UTILS_SRC_DIR, "index.ts") };
			}
			const rest = args.path.slice("@oh-my-pi/pi-utils/".length);
			const resolved = await resolveTargetFile(path.join(UTILS_SRC_DIR, rest));
			if (resolved) return { path: resolved };
			return undefined;
		});

		build.onResolve({ filter: /^(react|react-dom|lucide-react)(\/.*)?$/ }, args => {
			const resolved = vendorRequire.resolve(args.path, {
				paths: [VENDOR_NODE_MODULES],
			});
			return { path: resolved };
		});
	},
};

const INDEX_HTML = `<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>omp stats</title>
    <script>
      (function () {
        try {
          var stored = localStorage.getItem("omp-stats-theme");
          var system = matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
          var theme = stored === "light" || stored === "dark" ? stored : system;
          document.documentElement.dataset.theme = theme;
          document.documentElement.style.colorScheme = theme;
        } catch (e) {}
      })();
    </script>
    <link rel="stylesheet" href="index.css">
    <link rel="icon" type="image/x-icon" href="favicon.ico">
</head>
<body>
    <div id="root"></div>
    <script src="index.js" type="module"></script>
</body>
</html>`;

async function main() {
	await fs.rm(OUT_DIR, { recursive: true, force: true });
	await fs.mkdir(OUT_DIR, { recursive: true });

	console.log("Building omp stats client...");
	const result = await Bun.build({
		entrypoints: [path.join(STATS_CLIENT_DIR, "index.tsx")],
		outdir: OUT_DIR,
		target: "browser",
		format: "esm",
		minify: true,
		naming: "[dir]/[name].[ext]",
		plugins: [resolvePlugin],
		define: {
			"process.env.NODE_ENV": JSON.stringify("production"),
		},
	});

	if (!result.success) {
		console.error("Build failed");
		for (const message of result.logs) {
			console.error(message);
		}
		process.exit(1);
	}

	await fs.copyFile(path.join(STATS_CLIENT_DIR, "favicon.ico"), path.join(OUT_DIR, "favicon.ico"));
	await Bun.write(path.join(OUT_DIR, "index.html"), INDEX_HTML);

	const files = await fs.readdir(OUT_DIR);
	console.log("Built stats client assets:", files.sort().join(", "));
}

await main();
