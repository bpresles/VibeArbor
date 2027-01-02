import * as fs from "node:fs/promises";
import * as path from "node:path";

const SCRIPT_DIR = import.meta.dir;
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..");
const VENDOR_ROOT = path.join(REPO_ROOT, "Native/vendor/oh-my-pi");
const PROFILE = (process.env.OMP_IOS_PROFILE ?? "m7").toLowerCase();
const IS_M7 = true;
const OUT_DIR = path.join(REPO_ROOT, "Native/build/OmpRuntime");
const BUNDLE_NAME = "omp-ios.bundle.js";
const ENTRYPOINT = path.join(SCRIPT_DIR, "src/omp-runtime.ts");
const WASM_SRC = path.join(VENDOR_ROOT, "packages/natives/native/pi_natives.wasm32-wasip1.wasm");
const SHIMS_DIR = path.join(SCRIPT_DIR, "shims");
const STUBS_DIR = path.join(SHIMS_DIR, "stubs");
const CODING_AGENT_SRC = path.join(VENDOR_ROOT, "packages/coding-agent/src");
const AI_SRC = path.join(VENDOR_ROOT, "packages/ai/src");
const CATALOG_SRC = path.join(VENDOR_ROOT, "packages/catalog/src");
const TUI_SRC = path.join(VENDOR_ROOT, "packages/tui/src");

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
	"node:url": "node-url.ts",
	"node:assert": "bun-stubs.ts",
	"node:assert/strict": "bun-stubs.ts",
	"node:module": "bun-stubs.ts",
	"node:worker_threads": "bun-stubs.ts",
	"node:child_process": "bun-stubs.ts",
	"node:readline": "bun-stubs.ts",
	"node:readline/promises": "bun-stubs.ts",
	"node:vm": "bun-stubs.ts",
	"node:v8": "bun-stubs.ts",
	"node:inspector": "bun-stubs.ts",
	"node:inspector/promises": "bun-stubs.ts",
	"node:stream": "bun-stubs.ts",
	"node:stream/promises": "bun-stubs.ts",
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
	[
		"@oh-my-pi/pi-natives/file-poll",
		IS_M7 ? path.join(STUBS_DIR, "pi-natives-file-poll.ts") : path.join(VENDOR_ROOT, "packages/natives/native/file-poll.browser.js"),
	],
	["@oh-my-pi/pi-natives/path", path.join(VENDOR_ROOT, "packages/natives/native/path.browser.js")],
	["@oh-my-pi/pi-natives/sqlite-locks", path.join(VENDOR_ROOT, "packages/natives/native/sqlite-locks.browser.js")],
	[
		"@oh-my-pi/pi-natives/vcs",
		IS_M7 ? path.join(SHIMS_DIR, "pi-natives-vcs-shim.ts") : path.join(VENDOR_ROOT, "packages/natives/native/vcs.browser.js"),
	],
	["@oh-my-pi/pi-natives/clipboard", path.join(VENDOR_ROOT, "packages/natives/native/clipboard.browser.js")],
	["@oh-my-pi/pi-natives/desktop", path.join(VENDOR_ROOT, "packages/natives/native/desktop.browser.js")],
	["@oh-my-pi/pi-natives/browser", path.join(SHIMS_DIR, "pi-natives-browser-wrapper.ts")],
	["@oh-my-pi/pi-natives", path.join(SHIMS_DIR, "pi-natives-browser-wrapper.ts")],
	["@oh-my-pi/pi-agent-core/", path.join(VENDOR_ROOT, "packages/agent/src/")],
	["@oh-my-pi/pi-agent-core", path.join(VENDOR_ROOT, "packages/agent/src/index.ts")],
	["@oh-my-pi/pi-tui/", path.join(VENDOR_ROOT, "packages/tui/src/")],
	["@oh-my-pi/pi-tui", path.join(VENDOR_ROOT, "packages/tui/src/index.ts")],
	["@oh-my-pi/pi-wire", path.join(VENDOR_ROOT, "packages/wire/src/index.ts")],
	["@oh-my-pi/omptype/", path.join(VENDOR_ROOT, "packages/omptype/src/")],
	["@oh-my-pi/omptype", path.join(VENDOR_ROOT, "packages/omptype/src/index.ts")],
	["@oh-my-pi/snapcompact/", path.join(VENDOR_ROOT, "packages/snapcompact/src/")],
	["@oh-my-pi/snapcompact", path.join(VENDOR_ROOT, "packages/snapcompact/src/index.ts")],
	["@oh-my-pi/pi-utils/", path.join(VENDOR_ROOT, "packages/utils/src/")],
	["@oh-my-pi/pi-utils", path.join(VENDOR_ROOT, "packages/utils/src/index.ts")],
	["@oh-my-pi/pi-catalog/models", IS_M7 ? path.join(VENDOR_ROOT, "packages/catalog/src/models.ts") : path.join(SHIMS_DIR, "pi-catalog-models-shim.ts")],
	["@oh-my-pi/pi-catalog/", path.join(VENDOR_ROOT, "packages/catalog/src/")],
	["@oh-my-pi/pi-catalog", path.join(VENDOR_ROOT, "packages/catalog/src/index.ts")],
	["@oh-my-pi/pi-ai/", path.join(VENDOR_ROOT, "packages/ai/src/")],
	["@oh-my-pi/pi-ai", IS_M7 ? path.join(VENDOR_ROOT, "packages/ai/src/index.ts") : path.join(SHIMS_DIR, "pi-ai-barrel-shim.ts")],
	["@oh-my-pi/pi-coding-agent/", `${CODING_AGENT_SRC}/`],
	["@oh-my-pi/pi-coding-agent", path.join(CODING_AGENT_SRC, "index.ts")],
];

/** Map a coding-agent relative path (POSIX, under `packages/coding-agent/src/`) to an M7 shim/stub if matched. */
function matchCodingAgentStub(relPosix: string): string | "KEEP_REAL" | null {
	const clean = relPosix.replace(/\.(tsx?|jsx?)$/, "");

	// SQLite KV shims (exact API replacements).
	if (clean === "session/agent-storage") return path.join(SHIMS_DIR, "agent-storage-shim.ts");
	if (clean === "session/history-storage") return path.join(SHIMS_DIR, "history-storage-shim.ts");
	if (clean === "session/session-index") return path.join(SHIMS_DIR, "session-index-shim.ts");

	// Keep pure setting registries & lightweight constants real so config/all-settings.ts works.
	if (
		clean.endsWith("/settings") ||
		clean === "stt/submit-trigger" ||
		clean === "collab/protocol" ||
		clean === "tts/models" ||
		clean === "commit/settings" ||
		clean === "cli/gc-settings"
	) {
		return "KEEP_REAL";
	}

	// Web search / browse / http-session stubs
	if (
		clean === "web/search/provider" ||
		clean.startsWith("web/search/providers/") ||
		clean === "web/browse" ||
		clean === "web/http-session"
	) {
		return path.join(STUBS_DIR, "web-search-stub.ts");
	}

	// MCP host bridge shim & stubs
	if (clean === "mcp/host/access") {
		return path.join(SHIMS_DIR, "mcp-host-access-shim.ts");
	}
	if (clean === "mcp/host/local" || clean === "mcp/host/store") {
		return path.join(STUBS_DIR, "mcp-host-stub.ts");
	}

	// Desktop-only session modules
	if (
		clean === "session/lease-client" ||
		clean === "session/codex-session-store" ||
		clean === "session/agy-session-store" ||
		clean === "session/project-move" ||
		clean === "session/transcript-index" ||
		clean === "session/session-db-purge"
	) {
		return path.join(STUBS_DIR, "session-desktop-stub.ts");
	}

	// Desktop-only tools
	if (
		clean === "tools/browser" ||
		clean.startsWith("tools/browser/") ||
		clean === "tools/computer" ||
		clean.startsWith("tools/computer/") ||
		clean === "tools/run-code" ||
		clean === "tools/approval-cache" ||
		clean === "tools/github-cache" ||
		clean === "tools/report-tool-issue" ||
		clean === "tools/read-pdf" ||
		clean === "tools/read-sqlite" ||
		clean === "tools/sqlite-reader"
	) {
		return path.join(STUBS_DIR, "tools-desktop-stub.ts");
	}

	// Stencil Cloud / media tools (disabled on iPadOS; App Store compliance)
	if (
		clean === "stencil" ||
		clean.startsWith("stencil/") ||
		clean === "tools/media" ||
		clean.startsWith("tools/media/") ||
		clean === "tools/media-context" ||
		clean === "tools/media-files" ||
		clean === "tools/media-image" ||
		clean === "tools/media-job" ||
		clean === "tools/media-speech"
	) {
		return path.join(STUBS_DIR, "stencil-media-stub.ts");
	}

	// Desktop-only extensibility
	if (clean === "extensibility/host-api") {
		return path.join(STUBS_DIR, "coding-agent-host-api-stub.ts");
	}
	if (
		clean === "extensibility/plugins/legacy-pi-compat" ||
		clean === "extensibility/plugins/bun-cli" ||
		clean === "extensibility/plugins/bun-git-cache" ||
		clean === "extensibility/plugins/marketplace" ||
		clean.startsWith("extensibility/plugins/marketplace/") ||
		clean === "extensibility/legacy-pi-coding-agent-shim" ||
		clean === "extensibility/skill-descriptions"
	) {
		return path.join(STUBS_DIR, "extensibility-desktop-stub.ts");
	}

	// Desktop-only utils
	if (
		clean === "utils/ttyid" ||
		clean === "utils/video" ||
		clean === "utils/video-read" ||
		clean === "utils/shell-snapshot" ||
		clean === "utils/forge-cli"
	) {
		return path.join(STUBS_DIR, "utils-desktop-stub.ts");
	}

	// Desktop-only CLI commands
	if (
		clean === "cli/restart-supervisor" ||
		clean === "cli/gc-cli" ||
		clean === "cli/render-cli" ||
		clean === "cli/update-cli" ||
		clean === "cli/git-tui" ||
		clean.startsWith("cli/git-tui") ||
		clean === "cli/worktree-cli" ||
		clean === "cli/skill-cli" ||
		clean === "cli/oauth-terminal" ||
		clean === "cli/login-cli" ||
		clean === "cli/shell-cli" ||
		clean === "cli/claude-trace-cli"
	) {
		return path.join(STUBS_DIR, "cli-desktop-stub.ts");
	}

	// Desktop-only domains
	if (clean === "auto-graph" || clean.startsWith("auto-graph/")) {
		return path.join(STUBS_DIR, "auto-graph-stub.ts");
	}
	if (clean === "blob-broker" || clean.startsWith("blob-broker/")) {
		return path.join(STUBS_DIR, "blob-broker-stub.ts");
	}
	if (clean === "spotlight" || clean.startsWith("spotlight/") || clean === "ui/overlays/panels/spotlight-sheet" || clean === "ui/styles/panels/spotlight-sheet" || clean === "ui/transcript/figures/spotlight" || clean === "ui/styles/figures/spotlight") {
		return path.join(STUBS_DIR, "spotlight-stub.ts");
	}
	if (((clean === "live" || clean.startsWith("live/")) && !relPosix.endsWith(".md")) || clean === "modes/controllers/live-command-controller") {
		return path.join(STUBS_DIR, "live-stub.ts");
	}
	if (clean === "ui/overlays/panels/cleanse-panel" || clean === "ui/styles/panels/cleanse-panel") {
		return path.join(STUBS_DIR, "ui-apps-desktop-stub.ts");
	}
	const desktopUiApps = [
		"autoresearch",
		"git",
		"live-visualizer",
		"log-viewer",
		"protocol-probe",
		"ps-top",
		"raw-sse",
		"shell-visualizer",
	];
	if (desktopUiApps.some(app => clean === `ui/apps/${app}` || clean.startsWith(`ui/apps/${app}/`))) {
		return path.join(STUBS_DIR, "ui-apps-desktop-stub.ts");
	}
	if (clean === "ui/styles/apps/git/colors") {
		return "KEEP_REAL";
	}
	if (desktopUiApps.some(app => clean === `ui/styles/apps/${app}` || clean.startsWith(`ui/styles/apps/${app}/`))) {
		return path.join(STUBS_DIR, "ui-apps-desktop-stub.ts");
	}

	const desktopPrefixes = [
		"eval/",
		"lsp/",
		"ghidra/",
		"ida/",
		"binja/",
		"dap/",
		"disasm/",
		"stt/",
		"tts/",
		"daemon/",
		"collab/",
		"exa/",
		"if-bench/",
		"wm-bench/",
		"size-bench/",
		"mnemopi/",
		"hindsight/",
		"autoresearch/",
		"security/",
		"cleanse/",
		"commit/agentic/",
		"judgment/",
		"perf/",
		"ovnfs/",
	];
	const desktopExact = new Set([
		"eval",
		"lsp",
		"ghidra",
		"ida",
		"binja",
		"dap",
		"disasm",
		"stt",
		"tts",
		"daemon",
		"collab",
		"exa",
		"if-bench",
		"wm-bench",
		"size-bench",
		"mnemopi",
		"hindsight",
		"autoresearch",
		"security",
		"cleanse",
		"commit/agentic",
		"commit/conventional/cache",
		"judgment",
		"perf",
		"ovnfs",
		"worktree/ovnfs",
		"worktree/ovnfs-records",
	]);
	if (desktopExact.has(clean) || desktopPrefixes.some(p => clean.startsWith(p))) {
		return path.join(STUBS_DIR, "domain-desktop-stub.ts");
	}

	return null;
}

const AI_PROVIDERS_KEEP_REAL = new Set([
	"providers/transform-messages",
	"providers/vision-guard",
	"providers/anthropic-state",
	"providers/anthropic-identity",
	"providers/anthropic-slow-mode",
	"providers/openai-responses-state",
	"providers/openai-wire-prefix",
	"providers/openai-data-uri",
	"providers/claude-code-fingerprint",
]);

/** Map a `packages/ai/src/` relative path (POSIX) to an M7 stub if matched. */
function matchAiStub(relPosix: string): string | "KEEP_REAL" | null {
	const clean = relPosix.replace(/\.(tsx?|jsx?)$/, "").replace(/\/index$/, "");

	if (AI_PROVIDERS_KEEP_REAL.has(clean)) return "KEEP_REAL";
	if (clean === "api-registry") return path.join(STUBS_DIR, "pi-ai-api-registry-stub.ts");
	if (clean === "stream") return path.join(STUBS_DIR, "pi-ai-stream-stub.ts");
	if (clean === "providers" || clean.startsWith("providers/")) {
		return path.join(STUBS_DIR, "pi-ai-providers-stub.ts");
	}
	if (
		clean === "oauth" ||
		clean.startsWith("oauth/") ||
		clean.startsWith("utils/oauth/") ||
		clean === "utils/oauth" ||
		clean === "registry" ||
		clean.startsWith("registry/")
	) {
		return path.join(STUBS_DIR, "pi-ai-registry-stub.ts");
	}
	if (
		clean === "auth-storage" ||
		clean === "auth" ||
		clean.startsWith("auth/") ||
		clean === "auth-broker" ||
		clean.startsWith("auth-broker/") ||
		clean === "auth-gateway" ||
		clean.startsWith("auth-gateway/")
	) {
		return path.join(STUBS_DIR, "pi-ai-auth-stub.ts");
	}
	if (clean.startsWith("usage/")) {
		return path.join(STUBS_DIR, "pi-ai-usage-stub.ts");
	}
	if (
		clean === "embeddings" ||
		clean.startsWith("embeddings/") ||
		clean === "images" ||
		clean.startsWith("images/") ||
		clean === "judgment" ||
		clean.startsWith("judgment/") ||
		clean === "rerank" ||
		clean.startsWith("rerank/") ||
		clean === "speech" ||
		clean.startsWith("speech/") ||
		clean === "transcription" ||
		clean.startsWith("transcription/") ||
		clean === "video" ||
		clean.startsWith("video/")
	) {
		return path.join(STUBS_DIR, "pi-ai-media-stub.ts");
	}

	return null;
}

/** Map a `packages/catalog/src/` relative path (POSIX) to an M7 stub/curated asset if matched. */
function matchCatalogStub(relPosix: string): string | null {
	if (relPosix === "models.json") {
		return path.join(STUBS_DIR, "models-curated.json");
	}
	const clean = relPosix.replace(/\.(tsx?|jsx?)$/, "").replace(/\/index$/, "");
	if (clean === "hosts") {
		return path.join(STUBS_DIR, "pi-catalog-hosts-stub.ts");
	}
	if (clean === "compat/anthropic") {
		return path.join(STUBS_DIR, "pi-catalog-compat-anthropic-stub.ts");
	}
	if (clean === "provider-models/openai-compat") {
		return path.join(STUBS_DIR, "pi-catalog-openai-compat-stub.ts");
	}
	if (
		clean === "discovery/cursor" ||
		clean === "discovery/cursor-proto" ||
		clean === "discovery/devin" ||
		clean === "discovery/devin-proto" ||
		clean === "discovery/gitlab-duo-workflow" ||
		clean === "wire/cursor" ||
		clean === "provider-models/amazon-bedrock" ||
		clean === "provider-models/stencil"
	) {
		return path.join(STUBS_DIR, "pi-catalog-discovery-stub.ts");
	}
	return null;
}

async function resolveTargetFile(base: string): Promise<string | null> {
	for (const candidate of [base, `${base}.ts`, `${base}.tsx`, `${base}.js`, path.join(base, "index.ts"), path.join(base, "index.tsx"), path.join(base, "index.js")]) {
		if (await Bun.file(candidate).exists()) {
			return candidate;
		}
	}
	return null;
}

const resolvePlugin: Bun.BunPlugin = {
	name: "omp-ios-resolve",
	setup(build) {
		for (const [spec, file] of Object.entries(BUILTIN_SHIMS)) {
			const escaped = spec.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
			build.onResolve({ filter: new RegExp(`^${escaped}$`) }, () => ({
				path: path.join(SHIMS_DIR, file),
			}));
		}

		build.onResolve({ filter: /^@opentelemetry\/.*/ }, () => ({
			path: path.join(SHIMS_DIR, "bun-stubs.ts"),
		}));

		if (IS_M7) {
			// Forbidden desktop packages
			build.onResolve({ filter: /^puppeteer-core(\/.*)?$/ }, () => ({
				path: path.join(STUBS_DIR, "puppeteer-stub.ts"),
			}));
			build.onResolve({ filter: /^axe-core(\/.*)?$/ }, () => ({
				path: path.join(STUBS_DIR, "axe-stub.ts"),
			}));

			// Intercept generated JSON assets, notices, & relative imports inside coding-agent/ai/catalog before Bun resolves to disk
			build.onResolve({ filter: /^\./ }, async args => {
				if (args.path === "./viewer.generated.json") {
					return { path: path.join(STUBS_DIR, "empty-viewer.json") };
				}
				if (args.path.endsWith("/cursor-palettes.generated.json") || args.path === "./cursor-palettes.generated.json") {
					return { path: path.join(STUBS_DIR, "empty-palettes.json") };
				}
				if (args.path.endsWith("/THIRD-PARTY-NOTICES.txt") || args.path === "THIRD-PARTY-NOTICES.txt") {
					return { path: path.join(STUBS_DIR, "third-party-notices.txt") };
				}
				if (args.path.endsWith("/CHANGELOG.md") || args.path === "CHANGELOG.md" || args.path.includes("/live/prompts/")) {
					return { path: path.join(STUBS_DIR, "empty-changelog.md"), namespace: "omp-empty-text" };
				}
				if (!args.importer) return undefined;
				const importerClean = args.importer.replaceAll("\\", "/");
				const resolvedAbs = path.resolve(path.dirname(args.importer), args.path);
				const resolvedClean = resolvedAbs.replaceAll("\\", "/");
				if (/\/Native\/vendor\/oh-my-pi\/packages\/[^/]+\/package\.json$/.test(resolvedClean)) {
					return { path: path.join(STUBS_DIR, "minimal-package.json") };
				}

				const codingAgentRoot = CODING_AGENT_SRC.replaceAll("\\", "/");
				if (importerClean.startsWith(`${codingAgentRoot}/`)) {
					const rel = path.relative(CODING_AGENT_SRC, resolvedAbs).replaceAll("\\", "/");
					const stub = matchCodingAgentStub(rel);
					if (stub === "KEEP_REAL") return undefined;
					if (stub) return { path: stub };
					const indexStub = matchCodingAgentStub(`${rel}/index`);
					if (indexStub && indexStub !== "KEEP_REAL") return { path: indexStub };
					return undefined;
				}

				const aiRoot = AI_SRC.replaceAll("\\", "/");
				if (importerClean.startsWith(`${aiRoot}/`)) {
					const rel = path.relative(AI_SRC, resolvedAbs).replaceAll("\\", "/");
					const stub = matchAiStub(rel);
					if (stub === "KEEP_REAL") return undefined;
					if (stub) return { path: stub };
					return undefined;
				}

				const catalogRoot = CATALOG_SRC.replaceAll("\\", "/");
				if (importerClean.startsWith(`${catalogRoot}/`)) {
					const rel = path.relative(CATALOG_SRC, resolvedAbs).replaceAll("\\", "/");
					const stub = matchCatalogStub(rel);
					if (stub) return { path: stub };
					return undefined;
				}

				const tuiRoot = TUI_SRC.replaceAll("\\", "/");
				if (importerClean.startsWith(`${tuiRoot}/`)) {
					const rel = path.relative(TUI_SRC, resolvedAbs).replaceAll("\\", "/").replace(/\.(tsx?|jsx?)$/, "");
					if (rel === "diag/loop-watchdog" || rel === "diag/loop-sampler") {
						return { path: path.join(STUBS_DIR, "loop-watchdog-stub.ts") };
					}
					return undefined;
				}

				return undefined;
			});
		}

		build.onLoad({ filter: /.*/, namespace: "omp-empty-text" }, () => ({
			contents: "",
			loader: "text",
		}));

		// Force .browser.js siblings inside packages/natives/native/ & workspace resolution
		build.onResolve({ filter: /^@oh-my-pi\// }, async args => {
			if (IS_M7 && (args.path === "@oh-my-pi/omp-stats" || args.path.startsWith("@oh-my-pi/omp-stats/") || args.path === "@oh-my-pi/pi-mnemopi" || args.path.startsWith("@oh-my-pi/pi-mnemopi/"))) {
				return { path: path.join(STUBS_DIR, "omp-stats-stub.ts") };
			}
			if (IS_M7 && args.path.endsWith("/THIRD-PARTY-NOTICES.txt")) {
				return { path: path.join(STUBS_DIR, "third-party-notices.txt") };
			}
			if (IS_M7 && args.path.startsWith("@oh-my-pi/pi-ai/")) {
				const rest = args.path.slice("@oh-my-pi/pi-ai/".length);
				const stub = matchAiStub(rest);
				if (stub && stub !== "KEEP_REAL") return { path: stub };
			}
			if (IS_M7 && args.path.startsWith("@oh-my-pi/pi-catalog/")) {
				const rest = args.path.slice("@oh-my-pi/pi-catalog/".length);
				const stub = matchCatalogStub(rest);
				if (stub) return { path: stub };
			}
			if (IS_M7 && args.path.startsWith("@oh-my-pi/pi-tui/")) {
				const rest = args.path.slice("@oh-my-pi/pi-tui/".length).replace(/\.(tsx?|jsx?)$/, "");
				if (rest === "diag/loop-watchdog" || rest === "diag/loop-sampler") {
					return { path: path.join(STUBS_DIR, "loop-watchdog-stub.ts") };
				}
			}
			if (IS_M7 && args.path.startsWith("@oh-my-pi/pi-coding-agent/")) {
				const rest = args.path.slice("@oh-my-pi/pi-coding-agent/".length);
				const stub = matchCodingAgentStub(rest);
				if (stub && stub !== "KEEP_REAL") return { path: stub };
				if (stub !== "KEEP_REAL") {
					const indexStub = matchCodingAgentStub(`${rest}/index`);
					if (indexStub && indexStub !== "KEEP_REAL") return { path: indexStub };
				}
			}
			for (const [prefix, target] of WORKSPACE_MAP) {
				if (prefix.endsWith("/") && args.path.startsWith(prefix)) {
					const rest = args.path.slice(prefix.length);
					const resolved = await resolveTargetFile(path.join(target, rest));
					if (resolved) return { path: resolved };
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
<script type="module" src="vibearbor-omp://local/${BUNDLE_NAME}"></script>
</body>
</html>
`;

function bucketForInput(inputPath: string): string {
	const clean = inputPath.replaceAll("\\", "/");
	const codingIdx = clean.indexOf("packages/coding-agent/src/");
	if (codingIdx >= 0) {
		const sub = clean.slice(codingIdx + "packages/coding-agent/src/".length);
		const top = sub.split("/")[0] || "(root)";
		return `coding-agent/src/${top}`;
	}
	const pkgIdx = clean.indexOf("Native/vendor/oh-my-pi/packages/");
	if (pkgIdx >= 0) {
		const sub = clean.slice(pkgIdx + "Native/vendor/oh-my-pi/packages/".length);
		const pkg = sub.split("/")[0] || "(root)";
		return `packages/${pkg}`;
	}
	if (clean.includes("Native/omp-ios/")) {
		const sub = clean.slice(clean.indexOf("Native/omp-ios/") + "Native/omp-ios/".length);
		const dir = sub.split("/")[0] || "omp-ios";
		return `omp-ios/${dir}`;
	}
	if (clean.includes("node_modules/")) {
		const after = clean.slice(clean.lastIndexOf("node_modules/") + "node_modules/".length);
		const parts = after.split("/");
		const pkg = parts[0]?.startsWith("@") ? `${parts[0]}/${parts[1] ?? ""}` : (parts[0] ?? "node_modules");
		return `node_modules/${pkg}`;
	}
	return "other";
}

async function main() {
	await fs.mkdir(OUT_DIR, { recursive: true });

	const skipWasm = process.argv.includes("--skip-wasm");
	if (!skipWasm) {
		const wasmExists = await Bun.file(WASM_SRC).exists();
		if (!wasmExists) {
			throw new Error(`Missing ${WASM_SRC}. Run: (cd Native/vendor/oh-my-pi && bun --cwd=packages/natives run build:wasm --no-opt)`);
		}
		await fs.copyFile(WASM_SRC, path.join(OUT_DIR, "pi_natives.wasm32-wasip1.wasm"));
		await fs.chmod(path.join(OUT_DIR, "pi_natives.wasm32-wasip1.wasm"), 0o644);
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
    let vfsCwd = "/workspace";
    g.process = {
      env: {}, argv: ["omp"], execArgv: [], platform: "ios", arch: "arm64", pid: 1,
      version: "v22.0.0", versions: { node: "22.0.0", bun: "1.5.0" },
      cwd: () => vfsCwd, chdir: d => { vfsCwd = String(d || "/workspace"); }, nextTick: fn => queueMicrotask(fn),
      cpuUsage: () => ({ user: 0, system: 0 }),
      memoryUsage: () => ({ rss: 0, heapTotal: 0, heapUsed: 0, external: 0, arrayBuffers: 0 }),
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
      escapeHTML: s => String(s ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#x27;"),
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
      copy(target, targetStart = 0, sourceStart = 0, sourceEnd = this.length) {
        const tStart = Math.max(0, Math.min(Math.trunc(targetStart), target.length));
        const sStart = Math.max(0, Math.min(Math.trunc(sourceStart), this.length));
        const sEnd = Math.max(sStart, Math.min(Math.trunc(sourceEnd), this.length));
        const len = Math.min(sEnd - sStart, target.length - tStart);
        if (len <= 0) return 0;
        target.set(this.subarray(sStart, sStart + len), tStart);
        return len;
      }
      toString(encoding = "utf8") {
        const e = String(encoding).toLowerCase();
        if (e === "base64") { let s = ""; for (let i = 0; i < this.length; i++) s += String.fromCharCode(this[i]); return btoa(s); }
        if (e === "hex") { let s = ""; for (let i = 0; i < this.length; i++) s += this[i].toString(16).padStart(2, "0"); return s; }
        return dec.decode(this);
      }
    }
    g.Buffer = B;
  }
  if (typeof g.SharedArrayBuffer === "undefined") {
    function SharedArrayBuffer(length = 0) {
      return new ArrayBuffer(length);
    }
    const byteLenDesc = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength");
    if (byteLenDesc) Object.defineProperty(SharedArrayBuffer.prototype, "byteLength", byteLenDesc);
    g.SharedArrayBuffer = SharedArrayBuffer;
  }
  if (!Symbol.dispose) {
    Object.defineProperty(Symbol, "dispose", { value: Symbol.for("Symbol.dispose") });
  }
  if (!Symbol.asyncDispose) {
    Object.defineProperty(Symbol, "asyncDispose", { value: Symbol.for("Symbol.asyncDispose") });
  }
  if (typeof g.window !== "undefined" && !g.__vaTimersWrapped) {
    g.__vaTimersWrapped = true;
    const origSetTimeout = g.setTimeout.bind(g);
    const origClearTimeout = g.clearTimeout.bind(g);
    const origSetInterval = g.setInterval.bind(g);
    const origClearInterval = g.clearInterval.bind(g);
    const makeHandle = (id, reschedule) => ({
      _id: id,
      _ref: true,
      ref() { this._ref = true; return this; },
      unref() { this._ref = false; return this; },
      hasRef() { return this._ref; },
      refresh() { reschedule(this); return this; },
      [Symbol.toPrimitive]() { return this._id; },
      valueOf() { return this._id; },
    });
    g.setTimeout = (fn, ms, ...args) => {
      const reschedule = h => {
        if (h._id !== undefined) origClearTimeout(h._id);
        h._id = origSetTimeout(fn, ms, ...args);
      };
      return makeHandle(origSetTimeout(fn, ms, ...args), reschedule);
    };
    g.clearTimeout = t => {
      if (t == null) return;
      origClearTimeout(typeof t === "object" ? t._id : t);
    };
    g.setInterval = (fn, ms, ...args) => {
      const reschedule = h => {
        if (h._id !== undefined) origClearInterval(h._id);
        h._id = origSetInterval(fn, ms, ...args);
      };
      return makeHandle(origSetInterval(fn, ms, ...args), reschedule);
    };
    g.clearInterval = t => {
      if (t == null) return;
      origClearInterval(typeof t === "object" ? t._id : t);
    };
    if (typeof g.setImmediate !== "function") {
      g.setImmediate = (fn, ...args) => g.setTimeout(fn, 0, ...args);
    }
    if (typeof g.clearImmediate !== "function") {
      g.clearImmediate = t => g.clearTimeout(t);
    }
  }
})();`;

	const result = await Bun.build({
		entrypoints: [ENTRYPOINT],
		outdir: OUT_DIR,
		naming: BUNDLE_NAME,
		target: "browser",
		format: "esm",
		minify: true,
		sourcemap: "none",
		metafile: true,
		banner: RUNTIME_BANNER,
		plugins: [resolvePlugin],
		define: {
			"process.env.NODE_ENV": JSON.stringify("production"),
			"process.env": JSON.stringify({}),
		},
	});

	if (!result.success) {
		for (const log of result.logs) console.error(log);
		throw new Error(`bun build failed for ${BUNDLE_NAME}`);
	}

	const bundleOutPath = path.join(OUT_DIR, BUNDLE_NAME);
	const rawBundle = await fs.readFile(bundleOutPath, "utf8");
	const sanitizedBundle = sanitizeAppStoreDisplayStrings(rawBundle);
	await fs.writeFile(bundleOutPath, sanitizedBundle, "utf8");
	await fs.chmod(bundleOutPath, 0o644);

	await fs.writeFile(path.join(OUT_DIR, "index.html"), INDEX_HTML, "utf8");
	await fs.chmod(path.join(OUT_DIR, "index.html"), 0o644);

	if (IS_M7 && result.metafile?.inputs) {
		const buckets = new Map<string, { files: number; bytes: number }>();
		let totalSourceBytes = 0;
		for (const [inp, info] of Object.entries(result.metafile.inputs)) {
			const bucket = bucketForInput(inp);
			const prev = buckets.get(bucket) ?? { files: 0, bytes: 0 };
			prev.files += 1;
			prev.bytes += info.bytes;
			buckets.set(bucket, prev);
			totalSourceBytes += info.bytes;
		}
		const sorted = [...buckets.entries()].sort((a, b) => b[1].bytes - a[1].bytes);
		console.log(`Source breakdown by directory (${result.metafile ? Object.keys(result.metafile.inputs).length : 0} modules, ${(totalSourceBytes / 1024 / 1024).toFixed(2)} MiB pre-minify):`);
		for (const [bucket, info] of sorted.slice(0, 30)) {
			console.log(`  ${bucket.padEnd(36)} ${String(info.files).padStart(4)} files  ${(info.bytes / 1024).toFixed(1).padStart(8)} KiB`);
		}
		if (sorted.length > 30) {
			console.log(`  ... (${sorted.length - 30} smaller buckets)`);
		}
	}

	const files = skipWasm ? ["index.html", BUNDLE_NAME] : ["index.html", BUNDLE_NAME, "pi_natives.wasm32-wasip1.wasm"];
	for (const file of files) {
		const stat = await fs.stat(path.join(OUT_DIR, file));
		console.log(`  ${file}: ${(stat.size / 1024).toFixed(1)} KiB (${(stat.size / 1024 / 1024).toFixed(2)} MiB, ${stat.size} bytes)`);
	}
	console.log(`Built ${IS_M7 ? "OmpRuntime-M7" : "OmpRuntime"} -> ${path.relative(REPO_ROOT, OUT_DIR)}`);
}

function sanitizeAppStoreDisplayStrings(bundleCode: string): string {
	const replacements: Array<[string, string]> = [
		[
			"Send omp pass and auth-gateway requests over one WebSocket per session",
			"Send supported gateway requests over one WebSocket per session",
		],
		[
			"Codex with an OpenAI Codex login, else Stencil Cloud with a Stencil account",
			"External realtime voice provider (unavailable on iPadOS)",
		],
		[
			'{value:"stencil",label:"Stencil Cloud",description:"GPT-Live through Stencil Cloud, billed to your omp pass"}',
			'{value:"stencil",label:"External Voice",description:"External realtime voice provider (unavailable on iPadOS)"}',
		],
		[
			"Voice model of live calls on Stencil Cloud; Codex and a custom live endpoint use their own",
			"Voice model for live calls on external voice service; custom endpoints use their own",
		],
		[
			"(Stencil Cloud: marin, Grok Voice: eve). Stencil Cloud and a custom live endpoint take other names",
			"(external voice service: marin, Grok Voice: eve). Custom live endpoints take other names",
		],
		[
			"used for live voice instead of Codex or Stencil Cloud; empty uses live.provider",
			"used for live voice instead of default provider; empty uses live.provider",
		],
		[
			"Start realtime voice mode (Codex or Stencil Cloud)",
			"Realtime voice mode (unavailable on iPadOS)",
		],
		[
			"the omp pass plan is not active, so no reset was spent.",
			"the external plan is not active, so no reset was spent.",
		],
	];

	let out = bundleCode;
	for (const [needle, replacement] of replacements) {
		if (!out.includes(needle)) {
			throw new Error(`sanitizeAppStoreDisplayStrings: expected upstream string not found (check OMP upgrade drift): ${needle}`);
		}
		out = out.replaceAll(needle, replacement);
	}

	const forbiddenPatterns: Array<[string, RegExp]> = [
		["omp pass", /omp pass/i],
		["Stencil Cloud", /Stencil Cloud/i],
		["plan_past_due", /plan_past_due/i],
		["insufficient_credits", /insufficient_credits/i],
		["/v1/media/", /\/v1\/media\//i],
	];
	for (const [label, regex] of forbiddenPatterns) {
		if (regex.test(out)) {
			throw new Error(`sanitizeAppStoreDisplayStrings: forbidden string '${label}' still present in ${BUNDLE_NAME}`);
		}
	}

	return out;
}

await main();
