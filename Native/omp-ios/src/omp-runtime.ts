import * as path from "node:path";
import * as nodeFs from "../shims/node-fs";
import * as bunStubs from "../shims/bun-stubs";
import { AgentStorage } from "../shims/agent-storage-shim";
import { HistoryStorage } from "../shims/history-storage-shim";
import {
	BridgeMcpHostAccess,
	BridgeTunnel,
	STDIO_UNAVAILABLE_ERROR,
	createMcpHostAccess,
	holdSharedMcp,
	mcpHostAccess,
} from "../shims/mcp-host-access-shim";
import {
	ModelRegistryShim,
	NATIVE_KEYCHAIN_SENTINEL,
	modelRegistryShim,
	type ModelConfigInput,
	type NormalizedModelOverride,
	type SanitizedHostProvider,
} from "../shims/model-registry-shim";
import { flushOmpStores, hydrateOmpKV, setOmpStoreTransport, type OmpKVHydratePayload } from "../shims/omp-kv-hydration";
import * as vcsShim from "../shims/pi-natives-vcs-shim";
import {
	getVcsSnapshot,
	refreshVcsSnapshot,
	resetVcsForTest,
	setVcsBridge,
	setVcsSyncFallback,
	updateVcsSnapshot,
} from "../shims/pi-natives-vcs-shim";
import * as SessionIndexMod from "../shims/session-index-shim";
import * as piAiBarrelShim from "../shims/pi-ai-barrel-shim";
import {
	DIRECT_STREAM_DISABLED_MSG,
	complete,
	completeSimple,
	getHostDefaultStreamFn,
	setHostDefaultStreamFn,
	stream,
	streamSimple,
	type HostDefaultStreamFn,
} from "../shims/stubs/pi-ai-stream-stub";
import {
	HostBridge,
	getDefaultHostBridge,
	setDefaultHostBridge,
	type AgentsResult,
	type HostProviderEntry,
	type HostTransport,
	type OmpApprovalMode,
	type OmpComposerShape,
	type OmpConfigSyncPayload,
	type OmpModelOverrideCost,
	type OmpModelOverrideEntry,
	type OmpStatuslineConfigPayload,
	type OmpStatuslinePreset,
	type OmpVcsSnapshot,
	type OpenRouterKeyInfoReply,
	type PermissionDecision,
	type ProvidersSyncPayload,
	type StreamUsageEvent,
	type VcsGitResult,
} from "./host-bridge";
import { createInteractiveDriver, type InteractiveDriver } from "./interactive-driver";
import {
	PastelStatuslineController,
	type StatuslinePreset,
	type StatuslineRuntimeConfig,
} from "./pastel-statusline";
import {
	applyExternalChange,
	flushVfsWrites,
	getVfsBridgeConfig,
	handleVfsResult,
	hydrateVfs,
	resetVfsForTest,
	setVfsBridgeConfig,
	setVfsErrorHandler,
	setVfsRootAliases,
	setVfsSyncFallback,
	setVfsTransport,
	vfsStore,
	type VfsErrorEvent,
	type VfsErrorHandler,
	type VfsExternalChangeEntry,
	type VfsHydratePayload,
} from "./vfs-store";

import { Agent } from "@oh-my-pi/pi-agent-core/agent";
import type { AgentTool } from "@oh-my-pi/pi-agent-core/types";
import type { Model } from "@oh-my-pi/pi-ai";
import { getBundledModel } from "@oh-my-pi/pi-catalog/models";
import {
	EditStore,
	diffWords,
	highlightCode,
	initWasm,
	isWasmLoaded,
	nativeAddonStatus,
	shellReservedCommandNames,
	visibleWidth,
	warmHighlighter,
} from "@oh-my-pi/pi-natives/browser";
import { jsx, type UiNode } from "@oh-my-pi/pi-tui";
import { getAgentDir, getSessionsDir, setAgentDir, setProjectDir } from "@oh-my-pi/pi-utils";
import { EventBus } from "@oh-my-pi/pi-coding-agent/utils/event-bus";
import { reset as resetCapabilities } from "@oh-my-pi/pi-coding-agent/capability";
import { Settings, settings } from "@oh-my-pi/pi-coding-agent/config/settings";
import {
	cfgEnabledModels,
	cfgModelProviderOrder,
	cfgModelRoles,
} from "@oh-my-pi/pi-coding-agent/config/model-settings";
import type { ModelRegistry } from "@oh-my-pi/pi-coding-agent/config/model-registry";
import type { LoadedCustomCommand } from "@oh-my-pi/pi-coding-agent/extensibility/custom-commands/types";
import type {
	ExtensionApprovalAnswer,
	ExtensionApprovalPrompt,
	ExtensionUIContext,
	ExtensionUIDialogOptions,
} from "@oh-my-pi/pi-coding-agent/extensibility/extensions";
import { loadSkills, type Skill } from "@oh-my-pi/pi-coding-agent/extensibility/skills";
import { MCPManager } from "@oh-my-pi/pi-coding-agent/mcp/manager";
import { InteractiveMode } from "@oh-my-pi/pi-coding-agent/modes/interactive-mode";
import { AppFrame } from "@oh-my-pi/pi-coding-agent/modes/interactive/frame";
import {
	cfgComposerShape,
	cfgStatusLineLeftSegments,
	cfgStatusLinePreset,
	cfgStatusLineRightSegments,
	cfgSymbolPreset,
	cfgThemeDark,
	cfgThemeLight,
} from "@oh-my-pi/pi-coding-agent/modes/settings";
import { statusLineHost } from "@oh-my-pi/pi-coding-agent/modes/status-line-host";
import { AgentSession, type AgentSessionEvent } from "@oh-my-pi/pi-coding-agent/session/agent-session";
import { cfgCompactionModelThresholds } from "@oh-my-pi/pi-coding-agent/session/context-settings";
import { guardStreamFn } from "@oh-my-pi/pi-coding-agent/session/cost-gate";
import { SessionManager } from "@oh-my-pi/pi-coding-agent/session/session-manager";
import {
	cfgHideThinkingBlock,
	cfgSessionMaxCost,
	cfgSessionWarnCost,
	cfgSessionWorktreeScope,
} from "@oh-my-pi/pi-coding-agent/session/settings";
import { BUILTIN_SLASH_COMMANDS } from "@oh-my-pi/pi-coding-agent/slash-commands/builtin-registry";
import {
	cfgTaskAgentSoftRequestBudget,
	cfgTaskDisabledAgents,
} from "@oh-my-pi/pi-coding-agent/task/settings";
import { cfgToolsApprovalMode } from "@oh-my-pi/pi-coding-agent/tools/settings";
import { ApprovalDialog } from "@oh-my-pi/pi-coding-agent/ui/overlays/panels/approval-dialog";
import { singleNode } from "@oh-my-pi/pi-coding-agent/ui/extensions/render-output";
import { setSymbolPreset, setTheme, setThemeSlot } from "@oh-my-pi/pi-coding-agent/ui/theme/service";

const OMP_VERSION = "19.9.2";
const DEFAULT_WASM_URL = "vibearbor-omp://local/pi_natives.wasm32-wasip1.wasm";

// Upgrade globalThis.Bun so upstream modules using Bun.file / Bun.write / YAML / JSONC / CryptoHasher
// transparently route through our 3-layer VFS and pure-JS crypto.
const g = globalThis as any;
if (g.Bun) {
	g.Bun.file = bunStubs.file;
	g.Bun.write = bunStubs.write;
	g.Bun.Glob = bunStubs.Glob;
	g.Bun.escapeHTML = bunStubs.escapeHTML;
	if (!g.Bun.JSONL?.parseChunk) {
		g.Bun.JSONL = bunStubs.JSONL;
	}
	if (!g.Bun.CryptoHasher?.hash) {
		Object.assign(g.Bun, {
			YAML: bunStubs.YAML,
			JSONC: bunStubs.JSONC,
			SHA256: bunStubs.SHA256,
			SHA1: bunStubs.SHA1,
			CryptoHasher: bunStubs.CryptoHasher,
			hash: bunStubs.hash,
			Glob: bunStubs.Glob,
		});
	}
}

export function handleHostMessage(payload: Record<string, unknown>): void {
	if (!payload || typeof payload !== "object") return;
	const type = payload.type;

	if (type === "runtime.hydrate") {
		const vfsPayload =
			payload.vfs && typeof payload.vfs === "object" ? (payload.vfs as Record<string, unknown>) : null;
		const bridgeToken =
			typeof vfsPayload?.bridgeToken === "string"
				? vfsPayload.bridgeToken
				: typeof payload.bridgeToken === "string"
					? payload.bridgeToken
					: undefined;
		const bridgeBaseUrl =
			typeof vfsPayload?.bridgeBaseUrl === "string"
				? vfsPayload.bridgeBaseUrl
				: typeof payload.bridgeBaseUrl === "string"
					? payload.bridgeBaseUrl
					: undefined;
		if (bridgeToken !== undefined || bridgeBaseUrl !== undefined) {
			setVfsBridgeConfig({ token: bridgeToken, baseUrl: bridgeBaseUrl });
		}
		const ompConfigRoot =
			typeof vfsPayload?.ompConfigRoot === "string"
				? vfsPayload.ompConfigRoot
				: typeof payload.ompConfigRoot === "string"
					? payload.ompConfigRoot
					: undefined;
		const worktreeRoot =
			typeof vfsPayload?.worktreeRoot === "string"
				? vfsPayload.worktreeRoot
				: typeof payload.worktreeRoot === "string"
					? payload.worktreeRoot
					: undefined;
		if (ompConfigRoot !== undefined || worktreeRoot !== undefined) {
			setVfsRootAliases({ ompConfigRoot, worktreeRoot });
		}
		if (typeof ompConfigRoot === "string" && ompConfigRoot.trim()) {
			setAgentDir(path.posix.join(vfsStore.getRootAliases().ompConfigRoot, "agent"));
		}
		if (vfsPayload) {
			hydrateVfs(vfsPayload as VfsHydratePayload);
		}
		if (payload.ompKV && typeof payload.ompKV === "object") {
			hydrateOmpKV(payload.ompKV as OmpKVHydratePayload);
		}
		if (payload.providers && typeof payload.providers === "object") {
			modelRegistryShim.syncProviders(payload.providers as ProvidersSyncPayload);
		}
		if (payload.vcs && typeof payload.vcs === "object") {
			updateVcsSnapshot(payload.vcs as OmpVcsSnapshot);
		}
		getDefaultHostBridge().receive(payload);
		return;
	}

	if (type === "vfs.result") {
		handleVfsResult(payload);
		return;
	}

	if (type === "vfs.externalChange") {
		const rawPath = typeof payload.path === "string" ? payload.path : "";
		if (!rawPath) return;
		let entry: VfsExternalChangeEntry = null;
		if ("entry" in payload) {
			entry = (payload.entry ?? null) as VfsExternalChangeEntry;
		} else if (
			"kind" in payload ||
			"isDirectory" in payload ||
			"isSymbolicLink" in payload ||
			"deleted" in payload ||
			"content" in payload ||
			"contentBase64" in payload ||
			"base64" in payload ||
			"target" in payload ||
			"size" in payload ||
			"mtimeMs" in payload ||
			"mode" in payload
		) {
			entry = payload as VfsExternalChangeEntry;
		}
		applyExternalChange(rawPath, entry);
		return;
	}

	getDefaultHostBridge().receive(payload);
}

g.__vaOmpReceive = handleHostMessage;

export interface RuntimeInitOptions {
	wasmInput?: ArrayBuffer | Uint8Array | string;
	transport?: HostTransport;
	dark?: boolean;
	columns?: number;
	rows?: number;
}

const TOOL_SPECS: Array<{ name: string; label: string; description: string; parameters: Record<string, unknown> }> = [
	{
		name: "read",
		label: "Read File",
		description: "Read a file inside the active workspace worktree.",
		parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
	},
	{
		name: "write",
		label: "Write File",
		description: "Write a file inside the active workspace worktree.",
		parameters: { type: "object", properties: { path: { type: "string" }, content: { type: "string" } }, required: ["path", "content"] },
	},
	{
		name: "edit",
		label: "Edit File",
		description: "Edit a file inside the active workspace worktree with search/replace or hashline.",
		parameters: {
			type: "object",
			properties: { path: { type: "string" }, oldText: { type: "string" }, newText: { type: "string" } },
			required: ["path", "oldText", "newText"],
		},
	},
	{
		name: "grep",
		label: "Grep",
		description: "Search text across files inside the active worktree.",
		parameters: { type: "object", properties: { pattern: { type: "string" }, path: { type: "string" } }, required: ["pattern"] },
	},
	{
		name: "find",
		label: "Find Files",
		description: "Find files by glob or substring inside the active worktree.",
		parameters: { type: "object", properties: { query: { type: "string" } } },
	},
	{
		name: "bash",
		label: "Shell Command",
		description: "Run a sandboxed vibearbor-shell command inside the active worktree.",
		parameters: { type: "object", properties: { command: { type: "string" } }, required: ["command"] },
	},
	{
		name: "git",
		label: "Git",
		description: "Run an in-process Git command inside the active worktree.",
		parameters: { type: "object", properties: { args: { type: "array", items: { type: "string" } } }, required: ["args"] },
	},
	{
		name: "varbor",
		label: "VibeArbor CLI",
		description: "Invoke VibeArbor IDE CLI commands (panes, browser, pages, tasks, workspaces).",
		parameters: { type: "object", properties: { args: { type: "array", items: { type: "string" } } }, required: ["args"] },
	},
	{
		name: "web_fetch",
		label: "Web Fetch",
		description: "Fetch a public HTTPS URL via native URLSession and convert HTML/JSON/RSS/XML/text safely.",
		parameters: {
			type: "object",
			properties: {
				url: { type: "string" },
				format: { type: "string", enum: ["markdown", "text", "raw"] },
				maxChars: { type: "number" },
			},
			required: ["url"],
		},
	},
	{
		name: "web_search",
		label: "Web Search",
		description: "Search the web via user-configured BYOK Brave, Tavily, or Exa key stored in Keychain.",
		parameters: {
			type: "object",
			properties: {
				query: { type: "string" },
				maxResults: { type: "number" },
				provider: { type: "string", enum: ["brave", "tavily", "exa"] },
			},
			required: ["query"],
		},
	},
];

const DEFAULT_TOOL_OUTPUT_MAX_CHARS = 48_000;
const TOOL_OUTPUT_CHAR_LIMITS: Readonly<Record<string, number>> = {
	read: 48_000,
	bash: 24_000,
	git: 24_000,
	varbor: 24_000,
	grep: 24_000,
	find: 24_000,
	web_fetch: 24_000,
	web_search: 24_000,
};

function isHighSurrogate(code: number): boolean {
	return 0xD800 <= code && code <= 0xDBFF;
}

function isLowSurrogate(code: number): boolean {
	return 0xDC00 <= code && code <= 0xDFFF;
}

function sliceSafeHead(text: string, maxLen: number): string {
	let end = Math.min(maxLen, text.length);
	if (end > 0 && isHighSurrogate(text.charCodeAt(end - 1))) {
		end -= 1;
	}
	return text.slice(0, end);
}

/**
 * Defense-in-depth JS cap on host tool output so a single tool call can never
 * inject unbounded text into conversation history or exceed provider limits.
 */
export function capToolOutput(text: string, maxChars: number = DEFAULT_TOOL_OUTPUT_MAX_CHARS): string {
	if (maxChars <= 0) return "";
	const budget = maxChars > 1 ? maxChars - 1 : maxChars;
	if (text.length <= budget) return text;

	const formatMarker = (removed: number): string =>
		`\n...[output truncated by VibeArbor safety cap: removed ${removed} chars (~${Math.max(1, Math.round(removed / 4))} tokens) to prevent context overflow]...\n`;

	let headLen = Math.floor(budget * 0.7);
	let tailLen = Math.floor(budget * 0.25);
	let marker = formatMarker(text.length - headLen - tailLen);

	if (headLen + marker.length + tailLen > budget) {
		const available = Math.max(0, budget - marker.length);
		if (available === 0) {
			return sliceSafeHead(text, budget);
		}
		headLen = Math.floor(available * 0.74);
		tailLen = available - headLen;
		marker = formatMarker(text.length - headLen - tailLen);
		if (headLen + marker.length + tailLen > budget) {
			const shrink = headLen + marker.length + tailLen - budget;
			if (tailLen >= shrink) {
				tailLen -= shrink;
			} else {
				headLen = Math.max(0, headLen - (shrink - tailLen));
				tailLen = 0;
			}
		}
	}

	if (headLen > 0 && isHighSurrogate(text.charCodeAt(headLen - 1))) {
		headLen -= 1;
	}

	let tailStart = text.length - tailLen;
	if (tailLen > 0 && tailStart < text.length && isLowSurrogate(text.charCodeAt(tailStart))) {
		tailStart += 1;
	}

	const adjustedTailLen = text.length - tailStart;
	marker = formatMarker(text.length - headLen - adjustedTailLen);
	if (headLen + marker.length + adjustedTailLen > budget) {
		return sliceSafeHead(text, budget);
	}

	const head = text.slice(0, headLen);
	const tail = adjustedTailLen > 0 ? text.slice(tailStart) : "";
	return `${head}${marker}${tail}`;
}

const DESKTOP_ONLY_COMMANDS: Readonly<Record<string, string>> = {
	ssh: "/ssh is unavailable on iPadOS (outbound SSH subprocesses are not supported).",
	live: "/live realtime voice mode is unavailable on iPadOS.",
	browser: "/browser automation is unavailable on iPadOS.",
	collab: "/collab session sharing is unavailable on iPadOS.",
	restart: "/restart is unavailable on iPadOS; your session stays warm in place.",
	computer: "/computer desktop automation is unavailable on iPadOS.",
};

function makeFallbackModel(providerId: string, modelId: string): Model {
	const resolved = modelRegistryShim.findModel(providerId, modelId);
	if (resolved) return resolved;
	const catalog = getBundledModel(providerId, modelId);
	if (catalog) return catalog as Model;
	return {
		id: modelId || "default",
		name: modelId || "default",
		api: "openai-completions",
		provider: providerId || "byok",
		baseUrl: "",
		reasoning: false,
		input: ["text"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow: 128_000,
		maxTokens: 8_192,
		identity: { class: "unknown", family: modelId || "default" },
	} as unknown as Model;
}

function extractAssistantText(message: any): string {
	if (!message || !Array.isArray(message.content)) return "";
	return message.content
		.filter((b: any) => b?.type === "text" && typeof b.text === "string")
		.map((b: any) => b.text)
		.join("");
}

function extractAssistantThinking(message: any): string {
	if (!message || !Array.isArray(message.content)) return "";
	return message.content
		.filter((b: any) => b?.type === "thinking" && typeof b.thinking === "string")
		.map((b: any) => b.thinking)
		.join("");
}

function normalizeOptionalPositiveCost(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined;
}

function normalizeOptionalPositiveLimit(value: unknown): number | null {
	return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : null;
}

function isValidSymbolPreset(value: unknown): value is "unicode" | "nerd" | "ascii" {
	return value === "unicode" || value === "nerd" || value === "ascii";
}

function isValidApprovalMode(value: unknown): value is OmpApprovalMode {
	return value === "always-ask" || value === "always-ask-cached" || value === "write" || value === "yolo";
}

function isValidComposerShape(value: unknown): value is OmpComposerShape {
	return (
		value === "band" ||
		value === "box" ||
		value === "claude" ||
		value === "pi" ||
		value === "borderless" ||
		value === "rule" ||
		value === "field" ||
		value === "rail"
	);
}

function isValidStatuslinePreset(value: unknown): value is StatuslinePreset {
	return (
		value === "pastelOpenRouter" ||
		value === "compactIPadSplit" ||
		value === "minimal" ||
		value === "hidden"
	);
}

function canonicalizeJSON(value: unknown): unknown {
	if (Array.isArray(value)) {
		return value.map(canonicalizeJSON);
	}
	if (value && typeof value === "object") {
		const out: Record<string, unknown> = {};
		for (const key of Object.keys(value as Record<string, unknown>).sort()) {
			out[key] = canonicalizeJSON((value as Record<string, unknown>)[key]);
		}
		return out;
	}
	return value;
}

function settingValuesEqual(a: unknown, b: unknown): boolean {
	if (Object.is(a, b)) return true;
	if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) {
		return false;
	}
	return JSON.stringify(canonicalizeJSON(a)) === JSON.stringify(canonicalizeJSON(b));
}

function applyGlobalSetting<T>(
	s: Settings,
	setting: {
		get(scope: Settings): T;
		set(scope: Settings, value: T): void;
		clearOverride(scope: Settings): void;
	},
	value: T,
): void {
	setting.clearOverride(s);
	if (!settingValuesEqual(setting.get(s), value)) {
		setting.set(s, value);
	}
}

function sanitizeStringArray(raw: unknown): string[] {
	if (!Array.isArray(raw)) return [];
	return raw.map(v => (typeof v === "string" ? v.trim() : "")).filter(Boolean);
}

function sanitizeStringRecord(raw: unknown): Record<string, string> {
	if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
	const out: Record<string, string> = {};
	for (const [k, v] of Object.entries(raw)) {
		const key = k.trim();
		const val = typeof v === "string" ? v.trim() : "";
		if (key && val) out[key] = val;
	}
	return out;
}

function sanitizeSoftBudgetRecord(raw: unknown): Record<string, number> {
	if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
	const out: Record<string, number> = {};
	for (const [k, v] of Object.entries(raw)) {
		const key = k.trim();
		if (key && typeof v === "number" && Number.isSafeInteger(v) && v >= 0) {
			out[key] = v;
		}
	}
	return out;
}

function sanitizeCompactionModelThresholds(raw: unknown): Record<string, string | number> {
	if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
	const out: Record<string, string | number> = {};
	for (const [rawKey, rawVal] of Object.entries(raw)) {
		const key = rawKey.trim();
		if (!key || rawVal === null || rawVal === undefined) continue;
		const star = key.indexOf("*");
		if (star !== -1 && star !== key.length - 1) continue;
		const slash = key.indexOf("/");
		if (slash <= 0 || slash === key.length - 1) continue;

		if (typeof rawVal === "number") {
			if (Number.isSafeInteger(rawVal) && rawVal > 0) {
				out[key] = rawVal;
			}
		} else if (typeof rawVal === "string") {
			const trimmed = rawVal.trim();
			if (!trimmed) continue;
			if (/^\d+$/.test(trimmed)) {
				const num = Number(trimmed);
				if (Number.isSafeInteger(num) && num > 0) {
					out[key] = num;
				}
			} else if (/^f\d+$/i.test(trimmed)) {
				const num = Number(trimmed.slice(1));
				if (Number.isSafeInteger(num) && num > 0) {
					out[key] = trimmed;
				}
			} else if (/^\d+(?:\.\d+)?%$/.test(trimmed)) {
				const pct = Number(trimmed.slice(0, -1));
				if (Number.isFinite(pct) && pct > 0 && pct <= 100) {
					out[key] = trimmed;
				}
			}
		}
	}
	return out;
}

function setVfsProjectDir(dir: string): void {
	const proc = (globalThis as any).process;
	const origChdir = typeof proc?.chdir === "function" ? proc.chdir.bind(proc) : null;
	if (origChdir) {
		proc.chdir = (target: string) => {
			if (target === dir || vfsStore.existsSync(target)) {
				return;
			}
			return origChdir(target);
		};
	}
	try {
		setProjectDir(dir);
	} finally {
		if (origChdir) {
			proc.chdir = origChdir;
		}
	}
}

function makePermissionUuid(): string {
	return globalThis.crypto?.randomUUID?.() ?? `perm-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
}

function createModelRegistryAdapter(
	shim: ModelRegistryShim,
	adHocProviders: Set<string>,
	getFallbackModel: () => Model,
): ModelRegistry {
	const noopUnsub = () => () => {};
	const authStorage = {
		credentials: {
			onDisabled: noopUnsub,
			onGeneration: noopUnsub,
			onChange: noopUnsub,
			get: () => undefined,
			has: (provider: string) => shim.isAuthenticated(provider) || adHocProviders.has(provider),
			hasOAuth: () => false,
			list: () => [],
			isSealed: () => false,
			remove: async () => {},
			removeById: async () => false,
			revalidate: async () => {},
			reload: async () => {},
			poll: async () => {},
			snapshot: () => ({ credentials: [] }),
		},
		keys: {
			setResolver: () => {},
			describe: (provider: string) => (shim.isAuthenticated(provider) ? "iPadOS Keychain" : undefined),
			get: async (provider: string) => shim.getApiKey(provider),
			peek: (provider: string) => shim.getApiKey(provider),
			set: async () => {},
			delete: async () => {},
			source: (provider: string) => (shim.isAuthenticated(provider) ? "keychain" : undefined),
			has: (provider: string) => shim.isAuthenticated(provider) || adHocProviders.has(provider),
			setRuntimeOverride: () => {},
			clearRuntimeOverride: () => {},
		},
		oauth: {
			identity: () => undefined,
			accounts: () => [],
			list: () => [],
			login: async () => {
				throw new Error("OAuth login is handled natively in VibeArbor Settings.");
			},
			logout: async () => {},
			access: async () => undefined,
		},
		limits: {
			rearmServiceTier: async () => {},
			markServiceTierUnavailable: async () => false,
			mark: () => {},
			clear: () => {},
		},
		usage: {
			observe: () => {},
			reportingModelIds: () => [],
			invalidate: async () => {},
			providerFor: () => undefined,
			report: async () => null,
			ingestHeaders: () => {},
		},
		sessions: {
			pin: async () => {},
			permits: () => true,
			restrict: () => {},
			clear: () => {},
		},
		resets: {
			redeem: async () => ({ ok: false }),
			list: () => [],
		},
		blocks: {
			list: () => [],
		},
		getApiKey: async (provider: string) => shim.getApiKey(provider),
		reload: async () => {},
	};

	const withFallback = (models: Model[]): Model[] => {
		if (models.length > 0) return models;
		const fallback = getFallbackModel();
		return [fallback];
	};

	return {
		authStorage: authStorage as any,
		getAvailable: () => withFallback(shim.getAvailableModels() as unknown as Model[]),
		getAll: () => withFallback(shim.getAllModels() as unknown as Model[]),
		find: (provider: string, modelId: string) => {
			const found = shim.findModel(provider, modelId);
			if (found) return found as unknown as Model;
			const fallback = getFallbackModel();
			if (fallback.provider === provider && fallback.id === modelId) return fallback;
			return getBundledModel(provider, modelId) as unknown as Model | undefined;
		},
		getApiKey: async (model: Model) => {
			const key = shim.getApiKey(model.provider);
			if (key) return key;
			if (shim.isAuthenticated(model.provider) || adHocProviders.has(model.provider)) {
				return NATIVE_KEYCHAIN_SENTINEL;
			}
			return undefined;
		},
		getApiKeyForProvider: async (provider: string) => {
			const key = shim.getApiKey(provider);
			if (key) return key;
			if (shim.isAuthenticated(provider) || adHocProviders.has(provider)) {
				return NATIVE_KEYCHAIN_SENTINEL;
			}
			return undefined;
		},
		hasConfiguredAuth: (model: Model) => shim.isAuthenticated(model.provider) || adHocProviders.has(model.provider),
		hasConcreteAuth: (provider: string) => shim.isAuthenticated(provider) || adHocProviders.has(provider),
		isUsingSubscription: () => false,
		isUsingOAuth: () => false,
		refreshSelectedModelMetadata: async (model: Model) =>
			(shim.findModel(model.provider, model.id) as unknown as Model | undefined) ?? model,
		fitContextWindow: (model: Model) => model,
		hasLazyRuntimeMetadata: () => false,
		clearSuppressedSelector: () => {},
		modelsConfigPath: () => path.posix.join(getAgentDir(), "models.yml"),
		contextWindowTiers: () => [],
		getDiscoverableProviders: () => shim.getProviders().map(p => p.id),
		getProviderDiscoveryState: () => undefined,
		refreshIfStale: async () => false,
		onCatalogLanded: () => () => {},
		catalogRevision: 1,
		reapplyModelPolicies: async () => {},
		refreshProvider: async () => {},
		refreshDiscoverableProviders: async () => {},
		awaitInitialBackgroundRefresh: async () => {},
		drainConfigWarnings: () => [],
		getError: () => undefined,
		resolver: () => undefined,
		getProviderBaseUrl: (provider: string) => shim.getProvider(provider)?.baseURL,
		createStartupModelCacheHydrator: () => async () => {},
		dispose: () => {},
	} as unknown as ModelRegistry;
}

interface PendingPermissionEntry {
	permissionId: string;
	reason: string;
	resolve: (decision: PermissionDecision) => void;
	dismissTui: () => void;
}

export class OmpAgentRuntime {
	readonly bridge: HostBridge;
	agent: Agent | null = null;
	session: AgentSession | null = null;
	sessionManager: SessionManager | null = null;
	settings: Settings | null = null;
	mcpManager: MCPManager | null = null;
	skills: Skill[] = [];
	mode: InteractiveMode | null = null;
	frame: AppFrame | null = null;
	driver: InteractiveDriver | null = null;

	#providerId: string | null = null;
	#modelId = "unconfigured";
	#worktreeRoot = "/workspace";
	#agentDir = "/workspace/.omp/agent";
	#dark: boolean;
	#columns: number;
	#rows: number;
	#wasmLoaded = false;
	#wasmVersion: string | null = null;
	#wasmError: string | null = null;
	#tuiRunning = false;
	#status = "idle";
	#statusLineReady = false;
	#activeAssistantEntryId: string | null = null;
	#emittedUsageForActiveTurn = false;
	#pendingTurnReply: { onText: (text: string) => void; onError: (error: string) => void } | null = null;
	#seq = 0;
	#initPromise: Promise<Record<string, unknown>> | null = null;
	#eventBus = new EventBus();
	#subagentEventBus = new EventBus();
	#adHocProviders = new Set<string>();
	#modelRegistryAdapter: ModelRegistry;
	#pendingPermissions = new Map<string, PendingPermissionEntry>();
	#permissionOrder: string[] = [];
	#unsubs: Array<() => void> = [];
	#sessionUnsubs: Array<() => void> = [];
	#ensureSessionPromise: Promise<AgentSession> | null = null;
	#teardownPromise: Promise<void> | null = null;
	#activeStopPromise: Promise<void> | null = null;
	#reanchorPromise: Promise<void> = Promise.resolve();
	#workspaceFiles: string[] = [];
	#toolUiContext: ExtensionUIContext | null = null;
	#pastelStatusline: PastelStatuslineController | null = null;
	#statuslineConfig: StatuslineRuntimeConfig = {
		enabled: true,
		preset: "pastelOpenRouter",
		openRouterWeeklyLimitUSD: null,
		openRouterMonthlyLimitUSD: null,
	};
	#lastOmpConfig: OmpConfigSyncPayload | null = null;
	#pendingApprovalModeOverride: OmpApprovalMode | null | undefined = undefined;
	#configSyncQueue: Promise<void> = Promise.resolve();
	#discoveryGeneration = 0;
	#disposed = false;
	#inPermissionPrompt = false;
	#tuiTransition: Promise<void> = Promise.resolve();

	/** Lightweight shim adapter preserving `runtime.tui.draft()` / `permissionText()` inspection. */
	readonly tui = {
		draft: (): string => this.mode?.composer.text() ?? "",
		permissionText: (): string | null => {
			const topId = this.#permissionOrder.at(-1);
			return topId ? (this.#pendingPermissions.get(topId)?.reason ?? null) : null;
		},
	};

	constructor(options: RuntimeInitOptions = {}) {
		this.bridge = new HostBridge(options.transport);
		(g as Record<string, unknown>).__vibearborLaunchStatsDashboard = (opts?: { port?: number }) =>
			this.bridge.requestLaunchStatsDashboard(opts);
		this.#dark = options.dark ?? true;
		this.#columns = options.columns ?? 100;
		this.#rows = options.rows ?? 30;
		this.#modelRegistryAdapter = createModelRegistryAdapter(
			modelRegistryShim,
			this.#adHocProviders,
			() => this.#currentModel(),
		);
		this.#unsubs.push(
			this.bridge.onRuntimeHydrate(payload => {
				const task = this.#handleRuntimeHydrated(payload);
				this.#reanchorPromise = this.#reanchorPromise.then(
					() => task,
					() => task,
				);
			}),
			this.bridge.onOmpConfigSync(payload => {
				void this.applyOmpConfig(payload);
			}),
		);
	}

	#currentModel(): Model {
		const synced = modelRegistryShim.getSelectedModel();
		if (synced && (this.#modelId === "unconfigured" || !this.#providerId)) {
			this.#providerId = synced.provider;
			this.#modelId = synced.id;
			return synced as unknown as Model;
		}
		return makeFallbackModel(this.#providerId ?? "byok", this.#modelId);
	}

	async init(wasmInput?: ArrayBuffer | Uint8Array | string): Promise<Record<string, unknown>> {
		if (this.#initPromise) return this.#initPromise;
		this.#initPromise = this.#runInit(wasmInput);
		return this.#initPromise;
	}

	async #runInit(wasmInput?: ArrayBuffer | Uint8Array | string): Promise<Record<string, unknown>> {
		try {
			let source: ArrayBuffer | Uint8Array;
			if (wasmInput instanceof ArrayBuffer || wasmInput instanceof Uint8Array) {
				source = wasmInput;
			} else {
				const url = typeof wasmInput === "string" ? wasmInput : DEFAULT_WASM_URL;
				const response = await fetch(url);
				if (!response.ok) throw new Error(`HTTP ${response.status} loading ${url}`);
				source = await response.arrayBuffer();
			}
			await initWasm(source);
			this.#wasmLoaded = isWasmLoaded();
			const info = nativeAddonStatus();
			this.#wasmVersion = info.version || OMP_VERSION;
		} catch (err) {
			this.#wasmLoaded = false;
			this.#wasmError = err instanceof Error ? err.message : String(err);
		}

		try {
			await this.#ensureSession();
		} catch (err) {
			this.#wasmError = this.#wasmError ?? (err instanceof Error ? err.message : String(err));
		}

		const status = this.status();
		this.bridge.post({ type: "runtime.ready", ...status });
		return status;
	}

	async #handleRuntimeHydrated(payload: Record<string, unknown>): Promise<void> {
		if (this.#disposed) return;
		if (this.#activeStopPromise) {
			await this.#activeStopPromise.catch(() => {});
		}
		if (this.#ensureSessionPromise) {
			await this.#ensureSessionPromise.catch(() => {});
		}
		const aliases = vfsStore.getRootAliases();
		const expectedAgentDir = path.posix.join(aliases.ompConfigRoot, "agent");
		const expectedWorktreeRoot = aliases.worktreeRoot || this.#worktreeRoot;
		if (
			this.session &&
			!this.#tuiRunning &&
			!this.session.isStreaming &&
			!this.#pendingTurnReply &&
			(this.#agentDir !== expectedAgentDir || this.#worktreeRoot !== expectedWorktreeRoot)
		) {
			await this.#teardownSession();
			await this.#ensureSession().catch(() => {});
		}
		if (payload.ompConfig && typeof payload.ompConfig === "object") {
			await this.applyOmpConfig(payload.ompConfig as OmpConfigSyncPayload);
		}
	}

	async #teardownSession(): Promise<void> {
		if (this.#teardownPromise) return this.#teardownPromise;
		const promise = this.#performTeardownSession().finally(() => {
			if (this.#teardownPromise === promise) {
				this.#teardownPromise = null;
			}
		});
		this.#teardownPromise = promise;
		return promise;
	}

	async #performTeardownSession(): Promise<void> {
		if (this.#ensureSessionPromise) {
			await this.#ensureSessionPromise.catch(() => {});
		}
		await this.sessionManager?.flush?.().catch(() => {});
		await this.settings?.flush?.().catch(() => {});
		await this.flushVfsWrites().catch(() => {});

		for (const unsub of this.#sessionUnsubs) {
			try {
				unsub();
			} catch {
				// Ignore listener teardown errors.
			}
		}
		this.#sessionUnsubs.length = 0;
		const oldSession = this.session;
		this.session = null;
		this.sessionManager = null;
		this.agent = null;
		this.settings = null;
		this.mcpManager = null;
		this.#activeAssistantEntryId = null;
		this.#pendingTurnReply = null;
		this.#status = "idle";
		if (oldSession) {
			await oldSession.dispose().catch(() => {});
		}
	}

	async #ensureSession(preferredWorktreeRoot?: string): Promise<AgentSession> {
		if (this.#activeStopPromise) {
			await this.#activeStopPromise.catch(() => {});
		}
		if (this.#teardownPromise) {
			await this.#teardownPromise.catch(() => {});
		}
		if (this.session) return this.session;
		if (this.#ensureSessionPromise) return this.#ensureSessionPromise;
		this.#ensureSessionPromise = this.#createSession(preferredWorktreeRoot);
		try {
			return await this.#ensureSessionPromise;
		} finally {
			this.#ensureSessionPromise = null;
		}
	}

	async #createSession(preferredWorktreeRoot?: string): Promise<AgentSession> {
		if (this.session) return this.session;

		const aliases = vfsStore.getRootAliases();
		const targetWorktreeRoot = preferredWorktreeRoot || aliases.worktreeRoot || this.#worktreeRoot;
		if (targetWorktreeRoot) {
			this.#worktreeRoot = targetWorktreeRoot;
		}
		if (aliases.ompConfigRoot) {
			this.#agentDir = path.posix.join(aliases.ompConfigRoot, "agent");
		}
		setAgentDir(this.#agentDir);
		const sessionsDir = path.posix.join(this.#agentDir, "sessions");
		vfsStore.mkdirSync(this.#worktreeRoot, { recursive: true });
		vfsStore.mkdirSync(this.#agentDir, { recursive: true });
		vfsStore.mkdirSync(sessionsDir, { recursive: true });
		setVfsProjectDir(this.#worktreeRoot);

		this.settings = await Settings.init({ cwd: this.#worktreeRoot, agentDir: this.#agentDir });
		if (cfgSymbolPreset.provenance(this.settings) === "default") {
			await setSymbolPreset("nerd");
		}
		if (cfgSessionWorktreeScope.provenance(this.settings) === "default") {
			applyGlobalSetting(this.settings, cfgSessionWorktreeScope, "directory");
		}
		const encodedWorktreeDir = `--${path.posix.resolve(this.#worktreeRoot).replace(/^[/\\]/, "").replace(/[/\\:]/g, "-")}--`;
		const sessionDir = path.posix.join(sessionsDir, encodedWorktreeDir);
		vfsStore.mkdirSync(sessionDir, { recursive: true });
		this.sessionManager = SessionManager.create(this.#worktreeRoot, sessionDir);

		const access = await mcpHostAccess();
		this.mcpManager = new MCPManager(this.#worktreeRoot, undefined, undefined, access);

		try {
			const skillsRes = await loadSkills({
				cwd: this.#worktreeRoot,
				enableClaudeProject: true,
				enablePiUser: true,
				enablePiProject: true,
				enableAgentsUser: true,
				enableAgentsProject: true,
			});
			this.skills = skillsRes.skills;
		} catch {
			this.skills = [];
		}

		const tools: AgentTool<any>[] = TOOL_SPECS.map(spec => ({
			name: spec.name,
			label: spec.label,
			description: spec.description,
			parameters: spec.parameters as any,
			execute: async (toolCallId: string, params: unknown, signal?: AbortSignal) => {
				const res = await this.bridge.callHostTool(spec.name, params, toolCallId, signal, this.#worktreeRoot);
				const summary = res.diffPatch ? `${res.outputSummary}\n\n${res.diffPatch}` : res.outputSummary;
				const rawText = summary || (res.ok ? "ok" : "error");
				const maxChars = TOOL_OUTPUT_CHAR_LIMITS[spec.name] ?? DEFAULT_TOOL_OUTPUT_MAX_CHARS;
				return {
					content: [{ type: "text" as const, text: capToolOutput(rawText, maxChars) }],
					details: { diffPatch: res.diffPatch, title: res.title ?? spec.name, ok: res.ok },
				};
			},
		}));

		const rawHostStreamFn = this.bridge.createHostStreamFn(() => this.#providerId);
		const guardedHostStreamFn = guardStreamFn(rawHostStreamFn as any, () => this.session?.costGate);
		setHostDefaultStreamFn(guardedHostStreamFn as unknown as HostDefaultStreamFn);

		const initialModel = this.#currentModel();
		this.agent = new Agent({
			streamFn: guardedHostStreamFn as any,
			initialState: {
				model: initialModel,
				tools,
			},
		});

		const customCommands = this.#buildCustomCommands();
		const toolRegistry = new Map<string, AgentTool>(tools.map(t => [t.name, t]));
		const session = new AgentSession({
			agent: this.agent,
			sessionManager: this.sessionManager,
			settings: this.settings,
			modelRegistry: this.#modelRegistryAdapter,
			skills: this.skills,
			skillsReloadable: true,
			customCommands,
			toolRegistry,
			builtInToolNames: tools.map(t => t.name),
			memoryEnabled: false,
			interactivePrompts: true,
			allowSessionModelFallback: true,
			disableModelFallback: true,
			sideStreamFn: guardedHostStreamFn as any,
		});

		this.#sessionUnsubs.push(
			session.subscribe(event => {
				try {
					this.#onSessionEvent(event);
				} catch (err) {
					const msg = err instanceof Error ? err.message : String(err);
					this.#pendingTurnReply?.onError(msg);
					this.bridge.post({ type: "runtime.error", kind: "agentEvent", message: msg });
				}
			}),
			this.bridge.onStreamUsage(ev => {
				this.#emittedUsageForActiveTurn = true;
				this.#pastelStatusline?.recordStreamUsage(ev);
				this.bridge.post({
					type: "agent.event",
					eventType: "usage_update",
					usage: {
						inputTokens: ev.usage.input,
						outputTokens: ev.usage.output,
						cacheReadTokens: ev.usage.cacheRead,
						cacheWriteTokens: ev.usage.cacheWrite,
						reasoningTokens: (ev.usage as any).reasoningTokens ?? 0,
						costUsd: ev.usage.cost.total,
						...(ev.durationMs !== undefined ? { durationMs: ev.durationMs } : {}),
						...(ev.ttftMs !== undefined ? { ttftMs: ev.ttftMs } : {}),
					},
				});
			}),
			this.bridge.onVcsSnapshot(() => {
				this.mode?.statusLine.refreshVcs();
				this.#pastelStatusline?.refresh();
			}),
			this.bridge.onAgentsChanged(() => {
				this.#pastelStatusline?.refresh();
			}),
			modelRegistryShim.onChange(() => {
				const selected = modelRegistryShim.getSelectedModel();
				if (selected && this.session) {
					this.#providerId = selected.provider;
					this.#modelId = selected.id;
					void this.session.setModel(selected as unknown as Model).catch(() => {});
				}
				this.#pastelStatusline?.refresh();
				this.#pastelStatusline?.retryLimitIfErrored();
			}),
			this.sessionManager.onSessionNameChanged(() => {
				const sid = this.sessionManager?.getSessionId() ?? null;
				if (sid) {
					const title = this.sessionManager?.getSessionName();
					this.bridge.post({
						type: "agent.event",
						eventType: "session_changed",
						sessionId: sid,
						...(title ? { title } : {}),
					});
				}
			}),
			session.registerSessionChangeCallback(() => {
				const sid = this.sessionManager?.getSessionId() ?? null;
				if (sid) {
					const title = this.sessionManager?.getSessionName();
					this.bridge.post({
						type: "agent.event",
						eventType: "session_changed",
						sessionId: sid,
						...(title ? { title } : {}),
					});
				}
			}),
		);

		this.#statusLineReady = typeof statusLineHost?.getSettings === "function";
		this.session = session;
		if (this.#lastOmpConfig) {
			await this.applyOmpConfig({ ...this.#lastOmpConfig, reloadDiscovery: false });
		}
		if (this.settings) {
			if (cfgToolsApprovalMode.provenance(this.settings) === "default") {
				applyGlobalSetting(this.settings, cfgToolsApprovalMode, "write");
			}
			if (this.#pendingApprovalModeOverride !== undefined) {
				if (this.#pendingApprovalModeOverride === null) {
					cfgToolsApprovalMode.clearOverride(this.settings);
				} else {
					cfgToolsApprovalMode.override(this.settings, this.#pendingApprovalModeOverride);
				}
			}
		}
		return session;
	}

	dispose(): void {
		if (this.#disposed) return;
		this.#disposed = true;
		for (const unsub of this.#sessionUnsubs) {
			try {
				unsub();
			} catch {
				// Ignore teardown listener errors.
			}
		}
		this.#sessionUnsubs.length = 0;
		for (const unsub of this.#unsubs) {
			try {
				unsub();
			} catch {
				// Ignore teardown listener errors.
			}
		}
		this.#unsubs.length = 0;
		this.#pastelStatusline?.dispose();
		this.#pastelStatusline = null;
	}

	async applyOmpConfig(config: OmpConfigSyncPayload): Promise<void> {
		if (this.#disposed || !config || typeof config !== "object") return;

		const merged: OmpConfigSyncPayload = { ...(this.#lastOmpConfig ?? {}) };
		for (const [k, v] of Object.entries(config)) {
			if (v !== undefined) {
				(merged as Record<string, unknown>)[k] = v;
			}
		}
		if (config.statusline && typeof config.statusline === "object") {
			merged.statusline = {
				...(this.#lastOmpConfig?.statusline ?? {}),
				...config.statusline,
			};
		}
		this.#lastOmpConfig = merged;

		const modelConfig: ModelConfigInput = {};
		if ("modelOverrides" in config && config.modelOverrides !== undefined) {
			modelConfig.modelOverrides = config.modelOverrides;
		}
		if ("enabledModels" in config && config.enabledModels !== undefined) {
			modelConfig.enabledModels = config.enabledModels;
		}
		if ("modelProviderOrder" in config && config.modelProviderOrder !== undefined) {
			modelConfig.modelProviderOrder = config.modelProviderOrder;
		}
		if ("modelRoles" in config && config.modelRoles !== undefined) {
			modelConfig.modelRoles = config.modelRoles;
		}
		if (Object.keys(modelConfig).length > 0) {
			modelRegistryShim.applyModelConfig(modelConfig);
		}

		if (config.statusline && typeof config.statusline === "object") {
			if (typeof config.statusline.enabled === "boolean") {
				this.#statuslineConfig.enabled = config.statusline.enabled;
			}
			if (isValidStatuslinePreset(config.statusline.preset)) {
				this.#statuslineConfig.preset = config.statusline.preset;
			}
			if ("openRouterWeeklyLimitUSD" in config.statusline) {
				this.#statuslineConfig.openRouterWeeklyLimitUSD = normalizeOptionalPositiveLimit(
					config.statusline.openRouterWeeklyLimitUSD,
				);
			}
			if ("openRouterMonthlyLimitUSD" in config.statusline) {
				this.#statuslineConfig.openRouterMonthlyLimitUSD = normalizeOptionalPositiveLimit(
					config.statusline.openRouterMonthlyLimitUSD,
				);
			}
			this.#pastelStatusline?.configure(this.#statuslineConfig);
		}

		const s = this.settings;
		let darkThemeToApply: string | null = null;
		let lightThemeToApply: string | null = null;
		let symbolPresetToApply: "unicode" | "nerd" | "ascii" | null = null;

		if (s) {
			if ("modelRoles" in config && config.modelRoles !== undefined) {
				applyGlobalSetting(s, cfgModelRoles, sanitizeStringRecord(config.modelRoles));
			}
			if ("enabledModels" in config && config.enabledModels !== undefined) {
				applyGlobalSetting(s, cfgEnabledModels, sanitizeStringArray(config.enabledModels));
			}
			if ("modelProviderOrder" in config && config.modelProviderOrder !== undefined) {
				applyGlobalSetting(s, cfgModelProviderOrder, sanitizeStringArray(config.modelProviderOrder));
			}
			if ("compactionModelThresholds" in config && config.compactionModelThresholds !== undefined) {
				try {
					applyGlobalSetting(
						s,
						cfgCompactionModelThresholds,
						sanitizeCompactionModelThresholds(config.compactionModelThresholds) as any,
					);
				} catch {
					// Ignore invalid threshold formats gracefully.
				}
			}
			if (typeof config.darkTheme === "string" && config.darkTheme.trim()) {
				darkThemeToApply = config.darkTheme.trim();
				applyGlobalSetting(s, cfgThemeDark, darkThemeToApply);
			}
			if (typeof config.lightTheme === "string" && config.lightTheme.trim()) {
				lightThemeToApply = config.lightTheme.trim();
				applyGlobalSetting(s, cfgThemeLight, lightThemeToApply);
			}
			if (isValidSymbolPreset(config.symbolPreset)) {
				symbolPresetToApply = config.symbolPreset;
				applyGlobalSetting(s, cfgSymbolPreset, symbolPresetToApply);
			}
			if (isValidComposerShape(config.composerShape)) {
				applyGlobalSetting(s, cfgComposerShape, config.composerShape);
				this.frame?.setShape(config.composerShape);
				this.mode?.syncComposerShape();
				if (this.#tuiRunning) {
					this.mode?.shell.host?.presentNow?.();
				}
			}
			if (typeof config.hideThinkingBlock === "boolean") {
				applyGlobalSetting(s, cfgHideThinkingBlock, config.hideThinkingBlock);
				if (this.mode) {
					this.mode.hideThinkingBlock = config.hideThinkingBlock;
				}
			}
			if ("sessionWarnCost" in config) {
				const warnCost = normalizeOptionalPositiveCost(config.sessionWarnCost);
				cfgSessionWarnCost.clearOverride(s);
				if (warnCost !== undefined) {
					if (cfgSessionWarnCost.get(s) !== warnCost) {
						cfgSessionWarnCost.set(s, warnCost);
					}
				} else if (cfgSessionWarnCost.get(s) !== undefined) {
					cfgSessionWarnCost.unset(s);
				}
			}
			if ("sessionMaxCost" in config) {
				const maxCost = normalizeOptionalPositiveCost(config.sessionMaxCost);
				cfgSessionMaxCost.clearOverride(s);
				if (maxCost !== undefined) {
					if (cfgSessionMaxCost.get(s) !== maxCost) {
						cfgSessionMaxCost.set(s, maxCost);
					}
				} else if (cfgSessionMaxCost.get(s) !== undefined) {
					cfgSessionMaxCost.unset(s);
				}
			}
			if ("agentSoftRequestBudget" in config && config.agentSoftRequestBudget !== undefined) {
				applyGlobalSetting(s, cfgTaskAgentSoftRequestBudget, sanitizeSoftBudgetRecord(config.agentSoftRequestBudget));
			}
			if ("disabledAgents" in config && config.disabledAgents !== undefined) {
				applyGlobalSetting(s, cfgTaskDisabledAgents, sanitizeStringArray(config.disabledAgents));
			}
			if (isValidApprovalMode(config.approvalMode)) {
				applyGlobalSetting(s, cfgToolsApprovalMode, config.approvalMode);
			}
		}

		// Re-sync the currently selected model onto session/agent so overridden fields (e.g. contextWindow) take effect immediately.
		const selected =
			modelRegistryShim.getSelectedModel() ??
			(this.#providerId ? modelRegistryShim.findModel(this.#providerId, this.#modelId) : undefined);
		if (selected) {
			this.#providerId = selected.provider;
			this.#modelId = selected.id;
			this.agent?.setModel(selected as unknown as Model);
		}

		this.mode?.statusLine.refresh();
		this.#pastelStatusline?.refresh(true);

		const shouldReloadDiscovery = config.reloadDiscovery === true;
		const discoveryGeneration = shouldReloadDiscovery ? ++this.#discoveryGeneration : 0;

		if (!darkThemeToApply && !lightThemeToApply && !symbolPresetToApply && !(selected && this.session) && !shouldReloadDiscovery) {
			return;
		}

		const runAsync = async () => {
			if (this.#disposed) return;
			if (darkThemeToApply) {
				await setThemeSlot("dark", darkThemeToApply).catch(() => {});
				if (this.#dark) {
					await setTheme(darkThemeToApply).catch(() => {});
				}
			}
			if (lightThemeToApply) {
				await setThemeSlot("light", lightThemeToApply).catch(() => {});
				if (!this.#dark) {
					await setTheme(lightThemeToApply).catch(() => {});
				}
			}
			if (symbolPresetToApply) {
				await setSymbolPreset(symbolPresetToApply).catch(() => {});
			}
			if (selected && this.session) {
				await this.session.setModel(selected as unknown as Model).catch(() => {});
			}
			if (shouldReloadDiscovery) {
				await this.#reloadDiscovery(discoveryGeneration);
			}
		};

		const queued = this.#configSyncQueue.then(runAsync, runAsync);
		this.#configSyncQueue = queued.then(
			() => undefined,
			() => undefined,
		);
		await queued;
	}

	async #reloadDiscovery(generation: number): Promise<void> {
		if (this.#disposed) return;
		if (this.session) {
			try {
				await this.session.refreshSkillsAndCommands();
				if (generation === this.#discoveryGeneration && !this.#disposed) {
					this.skills = [...this.session.skills];
				}
			} catch {
				// Preserve existing skills if refresh fails.
			}
			await this.mode
				?.refreshSlashCommandState(this.#worktreeRoot, this.session.slashCommands)
				.catch(() => {});
			return;
		}
		try {
			resetCapabilities();
			const skillsRes = await loadSkills({
				cwd: this.#worktreeRoot,
				enableClaudeProject: true,
				enablePiUser: true,
				enablePiProject: true,
				enableAgentsUser: true,
				enableAgentsProject: true,
			});
			if (generation === this.#discoveryGeneration && !this.#disposed) {
				this.skills = skillsRes.skills;
			}
		} catch {
			// Preserve existing skills if discovery fails.
		}
	}

	getEffectiveConfig() {
		const s = this.settings;
		const statuslineCfg = this.#pastelStatusline?.getConfig() ?? this.#statuslineConfig;
		const selectedModel =
			modelRegistryShim.getSelectedModel() ??
			this.session?.model ??
			this.agent?.state.model;

		const rawWarnCost = s ? cfgSessionWarnCost.get(s) : this.#lastOmpConfig?.sessionWarnCost;
		const rawMaxCost = s ? cfgSessionMaxCost.get(s) : this.#lastOmpConfig?.sessionMaxCost;
		const fallbackDark =
			typeof this.#lastOmpConfig?.darkTheme === "string" && this.#lastOmpConfig.darkTheme.trim()
				? this.#lastOmpConfig.darkTheme.trim()
				: "titanium";
		const fallbackLight =
			typeof this.#lastOmpConfig?.lightTheme === "string" && this.#lastOmpConfig.lightTheme.trim()
				? this.#lastOmpConfig.lightTheme.trim()
				: "light";

		return {
			statuslinePreset: statuslineCfg.preset,
			statuslineEnabled: statuslineCfg.enabled,
			openRouterWeeklyLimitUSD: statuslineCfg.openRouterWeeklyLimitUSD ?? null,
			openRouterMonthlyLimitUSD: statuslineCfg.openRouterMonthlyLimitUSD ?? null,
			hideThinkingBlock: s
				? cfgHideThinkingBlock.get(s)
				: Boolean(this.#lastOmpConfig?.hideThinkingBlock ?? false),
			composerShape: s
				? cfgComposerShape.get(s)
				: (isValidComposerShape(this.#lastOmpConfig?.composerShape) ? this.#lastOmpConfig.composerShape : "band"),
			symbolPreset: s
				? cfgSymbolPreset.get(s)
				: (isValidSymbolPreset(this.#lastOmpConfig?.symbolPreset) ? this.#lastOmpConfig.symbolPreset : "nerd"),
			darkTheme: s ? cfgThemeDark.get(s) : fallbackDark,
			lightTheme: s ? cfgThemeLight.get(s) : fallbackLight,
			warnCost: normalizeOptionalPositiveCost(rawWarnCost) ?? null,
			maxCost: normalizeOptionalPositiveCost(rawMaxCost) ?? null,
			modelRoles: s ? { ...cfgModelRoles.get(s) } : modelRegistryShim.getModelRoles(),
			enabledModels: s ? [...cfgEnabledModels.get(s)] : modelRegistryShim.getEnabledModels(),
			modelProviderOrder: s ? [...cfgModelProviderOrder.get(s)] : modelRegistryShim.getModelProviderOrder(),
			compactionModelThresholds: s
				? { ...cfgCompactionModelThresholds.get(s) }
				: sanitizeCompactionModelThresholds(this.#lastOmpConfig?.compactionModelThresholds),
			agentSoftRequestBudget: s
				? { ...cfgTaskAgentSoftRequestBudget.get(s) }
				: sanitizeSoftBudgetRecord(this.#lastOmpConfig?.agentSoftRequestBudget),
			disabledAgents: s
				? [...cfgTaskDisabledAgents.get(s)]
				: sanitizeStringArray(this.#lastOmpConfig?.disabledAgents),
			approvalMode: s
				? cfgToolsApprovalMode.get(s)
				: (isValidApprovalMode(this.#pendingApprovalModeOverride)
					? this.#pendingApprovalModeOverride
					: (isValidApprovalMode(this.#lastOmpConfig?.approvalMode) ? this.#lastOmpConfig.approvalMode : "write")),
			selectedModelContextWindow: selectedModel?.contextWindow ?? null,
			skillCount: this.skills.length,
			statuslineLines: this.#pastelStatusline?.getLastRenderedLines() ?? [],
		};
	}

	#buildCustomCommands(): LoadedCustomCommand[] {
		const helpCommand: LoadedCustomCommand = {
			path: "builtin:help",
			source: "ios-runtime",
			command: {
				name: "help",
				description: "Show available commands and keyboard shortcuts",
				execute: async (_args, ctx) => {
					const names = BUILTIN_SLASH_COMMANDS.map(c => `/${c.name}`).slice(0, 24).join("  ");
					ctx.ui.notify(
						`Commands: /help  /theme  /hotkeys  ${names}\nKeys: Enter send/steer · Tab complete · Ctrl+C cancel · Ctrl+D exit`,
						"info",
					);
				},
			},
		};
		const themeCommand: LoadedCustomCommand = {
			path: "builtin:theme",
			source: "ios-runtime",
			command: {
				name: "theme",
				description: "Switch between dark and light theme",
				execute: async (args, ctx) => {
					const trimmed = args.join(" ").trim().toLowerCase();
					const nextDark = trimmed === "dark" ? true : trimmed === "light" ? false : !this.#dark;
					this.setTheme(nextDark);
					ctx.ui.notify(`Theme switched to ${nextDark ? "dark" : "light"}.`, "info");
				},
			},
		};
		return [helpCommand, themeCommand];
	}

	status() {
		const bundleBytes = typeof g.__vaOmpBundleBytes === "number" ? (g.__vaOmpBundleBytes as number) : undefined;
		const slashCommandCount = BUILTIN_SLASH_COMMANDS.length + (this.session?.customCommands.length ?? 2) + (this.skills.length);
		const mcpServerCount = this.mcpManager?.getConnectedServers().length ?? 0;
		const sessionId = this.sessionManager?.getSessionId() ?? null;
		return {
			ompVersion: OMP_VERSION,
			wasmLoaded: this.#wasmLoaded,
			wasmVersion: this.#wasmVersion ?? OMP_VERSION,
			wasmError: this.#wasmError,
			tuiRunning: this.#tuiRunning,
			modelId: this.#modelId,
			worktreeRoot: this.#worktreeRoot,
			status: this.#status,
			...(bundleBytes !== undefined ? { bundleBytes } : {}),
			statusLineReady: this.#statusLineReady,
			slashCommandCount,
			mcpServerCount,
			sessionId,
		};
	}

	async sendPrompt(args: {
		prompt: string;
		providerId?: string;
		modelId?: string;
		worktreeRoot?: string;
		systemPrompt?: string;
	}): Promise<{ text: string; error: string | null }> {
		await this.#reanchorPromise;
		const session = await this.#ensureSession();
		if (args.providerId) {
			this.#providerId = args.providerId;
			this.#adHocProviders.add(args.providerId);
		}
		if (args.modelId) this.#modelId = args.modelId;
		if (args.worktreeRoot) {
			this.#syncWorktreeRoot(args.worktreeRoot);
		}

		const nextModel = makeFallbackModel(this.#providerId ?? "byok", this.#modelId);
		if (this.agent) {
			this.agent.setModel(nextModel);
			if (args.systemPrompt !== undefined) {
				this.agent.setSystemPrompt(args.systemPrompt);
			}
		}
		try {
			await session.setModel(nextModel);
		} catch {
			// Fallback to direct agent model assignment if provider isn't registered yet.
			this.agent?.setModel(nextModel);
		}
		this.mode?.statusLine.refresh();

		const text = (args.prompt ?? "").trim();
		if (!text) return { text: "", error: null };

		if (session.isStreaming) {
			await this.steer(text);
			return { text: "", error: null };
		}

		let turnText = "";
		let turnError: string | null = null;
		const capture = {
			onText: (value: string) => {
				if (value) turnText = value;
			},
			onError: (err: string) => {
				turnError = err;
			},
		};
		this.#pendingTurnReply = capture;
		try {
			await session.prompt(text);
			if (!turnError && this.agent?.state.error) {
				turnError = this.agent.state.error;
			}
			if (!turnError && !turnText) {
				const refusal = session.costGate.check();
				if (refusal) {
					turnError = refusal.message;
				}
			}
		} catch (err) {
			turnError = err instanceof Error ? err.message : String(err);
		} finally {
			if (this.#pendingTurnReply === capture) {
				this.#pendingTurnReply = null;
			}
		}
		return { text: turnText, error: turnError };
	}

	async steer(text: string): Promise<void> {
		const trimmed = text.trim();
		if (!trimmed) return;
		const session = await this.#ensureSession();
		if (session.isStreaming) {
			await session.steer(trimmed);
		} else {
			session.agent.steer({
				role: "user",
				content: [{ type: "text", text: trimmed }],
				timestamp: Date.now(),
			});
		}
		this.bridge.post({ type: "agent.event", eventType: "queued_steer", text: trimmed });
	}

	cancel(): void {
		void this.session?.abort();
		this.agent?.abort();
		for (const permissionId of [...this.#permissionOrder]) {
			this.resolvePermission(permissionId, "deny");
		}
		this.#status = "cancelled";
		this.bridge.post({ type: "agent.event", eventType: "cancelled" });
	}

	async clear(): Promise<void> {
		await this.session?.abort().catch(() => {});
		this.agent?.abort();
		this.agent?.clearMessages();
		this.#activeAssistantEntryId = null;
		for (const permissionId of [...this.#permissionOrder]) {
			this.resolvePermission(permissionId, "deny");
		}
		try {
			await this.session?.newSession();
		} catch {
			// Best-effort newSession if sessionManager reset fails.
		}
		this.mode?.clearTransientSessionUi({ sessionReplaced: true });
		this.mode?.resetTranscript();
		this.#pastelStatusline?.resetSessionStats();
		this.#status = "idle";
		this.bridge.post({ type: "agent.event", eventType: "cleared" });
	}

	#syncWorktreeRoot(worktreeRoot: string): void {
		if (!worktreeRoot) return;
		this.#worktreeRoot = worktreeRoot;
		vfsStore.mkdirSync(worktreeRoot, { recursive: true });
		setVfsProjectDir(worktreeRoot);
		this.sessionManager?.setCwdWithoutRelocation(worktreeRoot);
		this.mcpManager?.setCwd(worktreeRoot);
		this.mode?.statusLine.invalidateVcs();
		this.mode?.statusLine.refreshVcs();
		this.mode?.statusLine.refresh();
		this.#pastelStatusline?.refresh();
	}

	#enqueueTuiTransition<T>(fn: () => Promise<T>): Promise<T> {
		const next = this.#tuiTransition.then(fn, fn);
		this.#tuiTransition = next.then(
			() => undefined,
			() => undefined,
		);
		return next;
	}

	async startTUI(
		args: {
			columns?: number;
			rows?: number;
			dark?: boolean;
			modelId?: string;
			worktreeRoot?: string;
			files?: string[];
			approvalMode?: string;
			isApprovalModeOverride?: boolean;
		} = {},
	): Promise<void> {
		return this.#enqueueTuiTransition(() => this.#startTuiImpl(args));
	}

	async #startTuiImpl(
		args: {
			columns?: number;
			rows?: number;
			dark?: boolean;
			modelId?: string;
			worktreeRoot?: string;
			files?: string[];
			approvalMode?: string;
			isApprovalModeOverride?: boolean;
		} = {},
	): Promise<void> {
		await this.#reanchorPromise;
		const aliases = vfsStore.getRootAliases();
		const targetWorktreeRoot = args.worktreeRoot || aliases.worktreeRoot || this.#worktreeRoot;
		const expectedAgentDir = path.posix.join(aliases.ompConfigRoot, "agent");

		if (this.#tuiRunning && this.mode && this.driver) {
			if (
				(args.worktreeRoot && args.worktreeRoot !== this.#worktreeRoot) ||
				targetWorktreeRoot !== this.#worktreeRoot ||
				this.#agentDir !== expectedAgentDir
			) {
				await this.#stopTuiImpl(false);
			} else {
				if (this.settings && isValidApprovalMode(args.approvalMode)) {
					if (args.isApprovalModeOverride) {
						cfgToolsApprovalMode.override(this.settings, args.approvalMode);
					} else {
						applyGlobalSetting(this.settings, cfgToolsApprovalMode, args.approvalMode);
					}
				}
				if (typeof args.columns === "number") this.#columns = Math.max(20, Math.floor(args.columns));
				if (typeof args.rows === "number") this.#rows = Math.max(6, Math.floor(args.rows));
				if (typeof args.dark === "boolean") this.#dark = args.dark;
				if (args.modelId) this.#modelId = args.modelId;
				if (Array.isArray(args.files)) {
					this.setWorkspaceFiles(args.files);
				}
				this.driver.resize(this.#columns, this.#rows);
				this.driver.setDark(this.#dark);
				this.mode.statusLine.refreshVcs();
				this.mode.statusLine.refresh();
				this.#pastelStatusline?.resize(this.#columns);
				this.#pastelStatusline?.refresh(true);
				if (args.worktreeRoot) {
					void this.mode.refreshSlashCommandState(this.#worktreeRoot);
				}
				return;
			}
		}

		if (
			!this.#tuiRunning &&
			this.session &&
			(this.#worktreeRoot !== targetWorktreeRoot ||
				this.#agentDir !== expectedAgentDir ||
				this.session.messages.length > 0)
		) {
			await this.#teardownSession();
		}

		const session = await this.#ensureSession(targetWorktreeRoot);
		if (this.settings && isValidApprovalMode(args.approvalMode)) {
			if (args.isApprovalModeOverride) {
				cfgToolsApprovalMode.override(this.settings, args.approvalMode);
			} else {
				applyGlobalSetting(this.settings, cfgToolsApprovalMode, args.approvalMode);
			}
		}
		if (typeof args.columns === "number") this.#columns = Math.max(20, Math.floor(args.columns));
		if (typeof args.rows === "number") this.#rows = Math.max(6, Math.floor(args.rows));
		if (typeof args.dark === "boolean") this.#dark = args.dark;
		if (args.modelId) this.#modelId = args.modelId;
		this.#syncWorktreeRoot(targetWorktreeRoot);
		if (Array.isArray(args.files)) {
			this.setWorkspaceFiles(args.files);
		}

		if (this.settings && cfgStatusLinePreset.provenance(this.settings) === "default") {
			cfgStatusLinePreset.override(this.settings, "custom");
			cfgStatusLineLeftSegments.override(this.settings, []);
			cfgStatusLineRightSegments.override(this.settings, []);
		}

		const driver = createInteractiveDriver({
			columns: this.#columns,
			rows: this.#rows,
			dark: this.#dark,
			onOutput: ansi => this.bridge.post({ type: "tui.output", data: ansi }),
			onTitle: title => this.bridge.post({ type: "tui.title", title }),
			onInputFlushed: () => {
				if (this.#tuiRunning) this.mode?.shell.host?.presentNow?.();
			},
		});

		const frame = new AppFrame({
			version: OMP_VERSION,
			shape: this.settings ? cfgComposerShape.get(this.settings) : "band",
			quiet: false,
			intro: false,
			terminal: {
				native: false,
				driver: driver.options,
			},
		});

		const setToolUIContext = (uiContext: ExtensionUIContext, hasUI: boolean) => {
			this.#wrapExtensionUiContext(uiContext, hasUI);
		};

		const mode = new InteractiveMode(
			session,
			OMP_VERSION,
			setToolUIContext,
			undefined,
			this.mcpManager ?? undefined,
			this.#eventBus,
			frame,
			this.#subagentEventBus,
		);

		this.#installModeOverrides(mode);

		this.driver = driver;
		this.frame = frame;
		this.mode = mode;

		try {
			await mode.init({ suppressWelcomeIntro: true });
			if (this.settings && cfgSymbolPreset.provenance(this.settings) === "default") {
				await setSymbolPreset("nerd");
			}
			if (!this.#dark) {
				await setTheme(this.settings ? cfgThemeLight.get(this.settings) : "light").catch(() => {});
			} else if (this.settings && cfgThemeDark.provenance(this.settings) !== "default") {
				const darkTheme = cfgThemeDark.get(this.settings);
				if (darkTheme) {
					await setTheme(darkTheme).catch(() => {});
				}
			}
			this.#installPostInitHooks(mode);
			mode.statusLine.finishStartup();
			mode.statusLine.refreshVcs();

			if (session.messages.length > 0) {
				await mode.renderInitialMessages();
			}

			this.#pastelStatusline?.dispose();
			const statusline = new PastelStatuslineController({
				bridge: this.bridge,
				getSession: () => this.session,
				getSessionManager: () => this.sessionManager,
				getSettings: () => this.settings,
				getSessionModes: () => mode.sessionModes,
				getModel: () => this.session?.model ?? this.agent?.state.model,
				getWorktreeRoot: () => this.#worktreeRoot,
				setWidget: (key, content, options) => {
					this.#toolUiContext?.setWidget(key, content, options);
				},
				onChanged: () => {
					if (this.#tuiRunning) {
						mode.shell.host?.presentNow?.();
					}
				},
				columns: this.#columns,
				isDark: () => this.#dark,
			});
			this.#pastelStatusline = statusline;
			statusline.configure(this.#statuslineConfig);
			this.#tuiRunning = true;
			statusline.start();
			this.bridge.post({ type: "workspace.listFiles", worktreeRoot: this.#worktreeRoot });
		} catch (err) {
			this.#tuiRunning = false;
			this.#pastelStatusline?.dispose();
			this.#pastelStatusline = null;
			if (this.mode === mode) this.mode = null;
			if (this.frame === frame) this.frame = null;
			if (this.driver === driver) this.driver = null;
			mode.stop();
			try {
				await mode.shell.stop();
			} catch {
				// Best-effort shell cleanup.
			}
			driver.dispose();
			throw err;
		}
	}

	#installModeOverrides(mode: InteractiveMode): void {
		mode.shutdown = async () => {
			await this.stopTUI(true);
		};
		mode.requestShutdown = () => {
			void this.stopTUI(true);
		};
		mode.restart = async () => {
			mode.showWarning(DESKTOP_ONLY_COMMANDS.restart!);
		};
		mode.handleSSHCommand = async () => {
			mode.showWarning(DESKTOP_ONLY_COMMANDS.ssh!);
		};
		mode.handleLiveCommand = async () => {
			mode.showWarning(DESKTOP_ONLY_COMMANDS.live!);
		};
		mode.showGitUi = () => {
			void this.#showGitReport(mode);
		};
		mode.showAgentsDashboard = () => {
			void this.#showAgentsReport(mode);
		};
		const origShowHookConfirm = mode.showHookConfirm.bind(mode);
		mode.showHookConfirm = (title, message, dialogOptions, extra) => {
			if (this.#inPermissionPrompt) {
				return origShowHookConfirm(title, message, dialogOptions, extra);
			}
			return this.#runDualConfirm(title, message, dialogOptions, opts =>
				origShowHookConfirm(title, message, opts, extra),
			);
		};
	}

	#installPostInitHooks(mode: InteractiveMode): void {
		const origSubmit = mode.composer.onSubmit;
		mode.composer.onSubmit = async (text, richText) => {
			const trimmed = text.trim();
			if (trimmed.startsWith("/")) {
				const body = trimmed.slice(1);
				const sep = body.search(/[\s:]/);
				const cmd = (sep === -1 ? body : body.slice(0, sep)).toLowerCase();
				const argsStr = sep === -1 ? "" : body.slice(sep + 1).trim();

				if (cmd in DESKTOP_ONLY_COMMANDS) {
					mode.composer.setText("");
					mode.showWarning(DESKTOP_ONLY_COMMANDS[cmd]!);
					return;
				}
				if (cmd === "help") {
					mode.composer.setText("");
					const names = BUILTIN_SLASH_COMMANDS.map(c => `/${c.name}`).slice(0, 24).join("  ");
					mode.showStatus(
						`Commands: /help  /theme  /hotkeys  ${names}\nKeys: Enter send/steer · Tab complete · Ctrl+C cancel · Ctrl+D exit`,
					);
					return;
				}
				if (cmd === "theme") {
					mode.composer.setText("");
					const nextDark = argsStr.toLowerCase() === "dark" ? true : argsStr.toLowerCase() === "light" ? false : !this.#dark;
					this.setTheme(nextDark);
					mode.showStatus(`Theme switched to ${nextDark ? "dark" : "light"}.`);
					return;
				}
				if (cmd === "stats") {
					mode.composer.setText("");
					const tokens = argsStr ? argsStr.split(/\s+/).filter(Boolean) : [];
					let parsedPort: number | undefined;
					let parseError: string | null = null;
					for (let i = 0; i < tokens.length; i++) {
						const tok = tokens[i]!;
						if (tok === "--port" || tok === "-p") {
							const next = tokens[++i];
							if (!next || !/^\d+$/.test(next)) {
								parseError = "Invalid --port value. Usage: /stats [--port <1-65535>]";
								break;
							}
							const n = Number(next);
							if (!Number.isInteger(n) || n < 1 || n > 65535) {
								parseError = `Invalid port ${next}. Must be between 1 and 65535.`;
								break;
							}
							parsedPort = n;
						} else if (tok.startsWith("--port=")) {
							const raw = tok.slice("--port=".length);
							if (!raw || !/^\d+$/.test(raw)) {
								parseError = "Invalid --port value. Usage: /stats [--port <1-65535>]";
								break;
							}
							const n = Number(raw);
							if (!Number.isInteger(n) || n < 1 || n > 65535) {
								parseError = `Invalid port ${raw}. Must be between 1 and 65535.`;
								break;
							}
							parsedPort = n;
						} else {
							parseError = `Unknown argument '${tok}'. Usage: /stats [--port <1-65535>]`;
							break;
						}
					}
					if (parseError) {
						mode.showStatus(parseError);
						return;
					}
					try {
						await this.sessionManager?.flush?.().catch(() => {});
						await this.settings?.flush?.().catch(() => {});
						await this.flushVfsWrites();
						const result = await this.bridge.requestLaunchStatsDashboard(
							parsedPort !== undefined ? { port: parsedPort } : undefined,
						);
						mode.showStatus(`Dashboard available at: ${result.url} (sessions sync in the background)`);
					} catch (err) {
						const msg = err instanceof Error ? err.message : String(err);
						mode.showStatus(`Failed to open stats dashboard: ${msg}`);
					}
					return;
				}
				if (cmd === "exit" || cmd === "quit") {
					mode.composer.setText("");
					await this.stopTUI(true);
					return;
				}
			}
			if (origSubmit) {
				return origSubmit(text, richText);
			}
		};

		mode.interceptInput(event => {
			if (event.type !== "key" || event.key.kind === "release") return false;
			if (this.#permissionOrder.length === 0) return false;
			const activeId = this.#permissionOrder.at(-1);
			if (!activeId) return false;
			const keyId = event.key.id;
			if (keyId === "shift+a" || keyId === "ctrl+enter" || keyId === "ctrl+return" || keyId === "ctrl+j") {
				this.resolvePermission(activeId, "allowOnce");
				return true;
			}
			if (keyId === "shift+s") {
				this.resolvePermission(activeId, "allowSession");
				return true;
			}
			if (keyId === "shift+d") {
				this.resolvePermission(activeId, "deny");
				return true;
			}
			return false;
		});
	}

	async #showGitReport(mode: InteractiveMode): Promise<void> {
		const snap = getVcsSnapshot(this.#worktreeRoot);
		const repo = vcsShim.git(this.#worktreeRoot);
		if (!snap && !repo) {
			mode.showStatus("No git repository detected in current worktree.");
			return;
		}
		const head = repo?.headSync();
		const branch = snap?.branch ?? head?.branch ?? "detached";
		const sha = snap?.headShortSha ?? head?.commit?.slice(0, 7) ?? "unborn";
		const summary = repo ? await repo.statusSummary().catch(() => null) : null;
		const staged = snap?.stagedCount ?? summary?.staged ?? 0;
		const dirty = snap?.dirtyCount ?? summary?.unstaged ?? 0;
		mode.showStatus(`Git: ${branch} (${sha}) · staged=${staged} dirty=${dirty} · root=${this.#worktreeRoot}`);
	}

	async #showAgentsReport(mode: InteractiveMode): Promise<void> {
		try {
			const res = await this.bridge.agentsList({ worktreeRoot: this.#worktreeRoot });
			const items = Array.isArray(res.data) ? res.data : [];
			mode.showStatus(`Agents: ${items.length} active (${this.#worktreeRoot})`);
		} catch (err) {
			mode.showWarning(`Agents: ${err instanceof Error ? err.message : String(err)}`);
		}
	}

	#runDualConfirm(
		title: string,
		message: string,
		dialogOptions: ExtensionUIDialogOptions | undefined,
		invokeTui: (opts?: ExtensionUIDialogOptions) => Promise<boolean>,
	): Promise<boolean> {
		const permissionId = makePermissionUuid();
		const reason = message ? `${title}: ${message}` : title;
		const controller = new AbortController();
		const linked = dialogOptions?.signal
			? AbortSignal.any([dialogOptions.signal, controller.signal])
			: controller.signal;

		return new Promise<boolean>(resolve => {
			let settled = false;
			const settle = (decision: PermissionDecision, fromTui: boolean) => {
				if (settled) return;
				settled = true;
				this.#unregisterPermission(permissionId);
				if (!fromTui) controller.abort();
				this.#emitPermissionResolved(permissionId, decision, false);
				resolve(decision !== "deny");
			};

			this.#registerPermission({
				permissionId,
				reason,
				resolve: decision => settle(decision, false),
				dismissTui: () => controller.abort(),
			});

			this.bridge.post({
				type: "agent.event",
				eventType: "permission_request",
				permissionId,
				toolName: title || "confirm",
				reason,
			});

			this.#inPermissionPrompt = true;
			let tuiPromise: Promise<boolean>;
			try {
				tuiPromise = invokeTui({ ...dialogOptions, signal: linked });
			} finally {
				this.#inPermissionPrompt = false;
			}
			tuiPromise.then(
				ok => settle(ok ? "allowOnce" : "deny", true),
				() => settle("deny", true),
			);
		});
	}

	#wrapExtensionUiContext(uiContext: ExtensionUIContext, _hasUI: boolean): void {
		this.#toolUiContext = uiContext;
		const origConfirm = uiContext.confirm.bind(uiContext);
		const origApprove = uiContext.approve.bind(uiContext);

		uiContext.confirm = (title: string, message: string, dialogOptions?: ExtensionUIDialogOptions) =>
			this.#runDualConfirm(title, message, dialogOptions, opts => origConfirm(title, message, opts));

		uiContext.approve = async (prompt: ExtensionApprovalPrompt, dialogOptions?: ExtensionUIDialogOptions) => {
			const permissionId = makePermissionUuid();
			const reason = prompt.compact || prompt.full;
			const controller = new AbortController();
			const linked = dialogOptions?.signal
				? AbortSignal.any([dialogOptions.signal, controller.signal])
				: controller.signal;

			return new Promise<ExtensionApprovalAnswer>(resolve => {
				let settled = false;
				const settle = (decision: PermissionDecision, answer: ExtensionApprovalAnswer, fromTui: boolean) => {
					if (settled) return;
					settled = true;
					this.#unregisterPermission(permissionId);
					if (!fromTui) controller.abort();
					this.#emitPermissionResolved(permissionId, decision, false);
					resolve(answer);
				};

				this.#registerPermission({
					permissionId,
					reason,
					resolve: decision => {
						const answer: ExtensionApprovalAnswer =
							decision === "allowSession" ? "session" : decision === "allowOnce" ? "once" : "deny";
						settle(decision, answer, false);
					},
					dismissTui: () => controller.abort(),
				});

				this.bridge.post({
					type: "agent.event",
					eventType: "permission_request",
					permissionId,
					toolName: "approval",
					reason,
				});

				origApprove(prompt, { ...dialogOptions, signal: linked }).then(
					answer => {
						const decision: PermissionDecision =
							answer === "deny" ? "deny" : answer === "session" ? "allowSession" : "allowOnce";
						settle(decision, answer, true);
					},
					() => settle("deny", "deny", true),
				);
			});
		};
	}

	#registerPermission(entry: PendingPermissionEntry): void {
		this.#pendingPermissions.set(entry.permissionId, entry);
		this.#permissionOrder.push(entry.permissionId);
		this.#status = "waitingPermission";
	}

	#unregisterPermission(permissionId: string): void {
		this.#pendingPermissions.delete(permissionId);
		this.#permissionOrder = this.#permissionOrder.filter(id => id !== permissionId);
		if (this.#permissionOrder.length === 0) {
			this.#status = this.session?.isStreaming ? "running" : "idle";
		}
	}

	#emitPermissionResolved(
		permissionId: string,
		decision: PermissionDecision,
		isSwiftOriginated = false,
	): void {
		if (isSwiftOriginated) {
			this.bridge.post({ type: "tui.permission", decision, permissionId });
		}
		this.bridge.post({
			type: "agent.event",
			eventType: "permission_resolved",
			permissionId,
			decision,
		});
		this.bridge.resolvePermission(permissionId, decision);
	}

	resolvePermission(permissionId: string, decision: PermissionDecision): boolean {
		const entry = this.#pendingPermissions.get(permissionId);
		if (!entry) {
			// Still notify bridge cleanly if Swift dismissed an ID tracked only on Swift's side.
			this.bridge.resolvePermission(permissionId, decision);
			return false;
		}
		entry.resolve(decision);
		return true;
	}

	setPermissionState(text: string | null): void {
		if (!text) {
			for (const id of [...this.#permissionOrder]) {
				const entry = this.#pendingPermissions.get(id);
				if (entry) {
					this.#unregisterPermission(id);
					entry.dismissTui();
				}
			}
			this.#status = this.session?.isStreaming ? "running" : "idle";
			return;
		}

		const permissionId = makePermissionUuid();
		const dismissSlot = () => {
			if (!this.mode) return;
			this.mode.shell.dock.slot("approval").clear();
			this.mode.shell.focus(this.mode.composer.field);
		};
		const settle = (decision: PermissionDecision) => {
			if (!this.#pendingPermissions.has(permissionId)) return;
			this.#unregisterPermission(permissionId);
			dismissSlot();
			this.#emitPermissionResolved(permissionId, decision, true);
		};

		this.#registerPermission({
			permissionId,
			reason: text,
			resolve: decision => settle(decision),
			dismissTui: dismissSlot,
		});

		if (this.mode) {
			const slot = this.mode.shell.dock.slot("approval");
			let nowTick = 0;
			let node: UiNode | undefined;
			slot.set(
				() =>
					(node = singleNode(
						jsx(ApprovalDialog, {
							prompt: text,
							options: {
								strictKeys: false,
								session: { label: "Approve for session" },
								now: () => (nowTick++ === 0 ? 0 : 1000),
							},
							onApprove: choice => settle(choice.kind === "session" ? "allowSession" : "allowOnce"),
							onDeny: () => settle("deny"),
						}),
					)),
			);
			if (node) {
				this.mode.shell.focus(node);
			}
			this.mode.shell.host?.presentNow?.();
		}

		this.bridge.post({
			type: "agent.event",
			eventType: "permission_request",
			permissionId,
			toolName: "permission",
			reason: text,
		});
	}

	setWorkspaceFiles(files: string[]): void {
		if (!Array.isArray(files)) return;
		this.#workspaceFiles = files.slice(0, 500);
		// Materialize file entries into VFS so upstream CombinedAutocompleteProvider's @file Tab completion resolves them.
		const root = this.#worktreeRoot;
		for (const rel of this.#workspaceFiles) {
			const clean = String(rel ?? "").replace(/^\/+/, "");
			if (!clean || clean.includes("..")) continue;
			const abs = path.posix.join(root, clean);
			if (!vfsStore.peekStatSync(abs)) {
				const dir = path.posix.dirname(abs);
				vfsStore.hydrate({ dirs: [dir], files: { [abs]: "" } });
			}
		}
	}

	setApprovalModeOverride(mode: string | null): void {
		if (mode === null) {
			this.#pendingApprovalModeOverride = null;
			if (this.settings) {
				cfgToolsApprovalMode.clearOverride(this.settings);
			}
		} else if (isValidApprovalMode(mode)) {
			this.#pendingApprovalModeOverride = mode;
			if (this.settings) {
				cfgToolsApprovalMode.override(this.settings, mode);
			}
		}
		this.mode?.statusLine.refresh();
		this.#pastelStatusline?.refresh(true);
	}

	async stopTUI(emitExit = false): Promise<void> {
		return this.#enqueueTuiTransition(() => this.#stopTuiImpl(emitExit));
	}

	async #stopTuiImpl(emitExit = false): Promise<void> {
		if (this.#activeStopPromise) return this.#activeStopPromise;
		const promise = this.#performStopTuiImpl(emitExit).finally(() => {
			if (this.#activeStopPromise === promise) {
				this.#activeStopPromise = null;
			}
		});
		this.#activeStopPromise = promise;
		return promise;
	}

	async #performStopTuiImpl(emitExit = false): Promise<void> {
		this.#pendingApprovalModeOverride = undefined;
		if (this.settings) {
			cfgToolsApprovalMode.clearOverride(this.settings);
		}
		const wasActive =
			this.#tuiRunning || this.mode !== null || this.frame !== null || this.driver !== null;
		this.#tuiRunning = false;
		this.#pastelStatusline?.dispose();
		this.#pastelStatusline = null;
		this.#toolUiContext = null;
		const mode = this.mode;
		const frame = this.frame;
		const driver = this.driver;
		this.mode = null;
		this.frame = null;
		this.driver = null;

		await this.sessionManager?.flush?.().catch(() => {});
		await this.settings?.flush?.().catch(() => {});
		await this.flushVfsWrites().catch(() => {});

		if (mode) {
			mode.stop();
			try {
				await mode.shell.stop();
			} catch {
				// Best-effort shell stop.
			}
		} else if (frame) {
			try {
				await frame.shell.stop();
			} catch {
				// Best-effort frame shell stop.
			}
		}
		if (driver) {
			driver.dispose();
		}
		await this.#teardownSession();
		if (emitExit && wasActive) {
			this.bridge.post({ type: "tui.exit" });
		}
	}

	sendTUIInput(data: string): void {
		if (!this.#tuiRunning || !this.driver) return;
		this.driver.feedRawInput(data);
		this.mode?.shell.host?.presentNow?.();
	}

	resizeTUI(columns: number, rows: number): void {
		this.#columns = Math.max(20, Math.floor(columns));
		this.#rows = Math.max(6, Math.floor(rows));
		this.driver?.resize(this.#columns, this.#rows);
		this.#pastelStatusline?.resize(this.#columns);
	}

	setTheme(dark: boolean): void {
		this.#dark = dark;
		this.driver?.setDark(dark);
		const targetTheme = dark
			? (this.settings && cfgThemeDark.provenance(this.settings) !== "default"
				? cfgThemeDark.get(this.settings)
				: "dark")
			: (this.settings ? cfgThemeLight.get(this.settings) : "light");
		void setTheme(targetTheme || (dark ? "dark" : "light"))
			.then(() => {
				if (!this.#disposed && this.#tuiRunning) {
					this.#pastelStatusline?.refresh(true);
					this.mode?.shell.host?.presentNow?.();
				}
			})
			.catch(() => {});
		this.#pastelStatusline?.refresh(true);
		this.mode?.shell.host?.presentNow?.();
	}

	async flushVfsWrites(): Promise<void> {
		await Promise.all([flushVfsWrites(), flushOmpStores()]);
	}

	async smokeCheck(): Promise<Record<string, unknown>> {
		let width = 0;
		let highlighted = "";
		let diffCount = 0;
		let wasmTarget = "unloaded";
		if (this.#wasmLoaded) {
			wasmTarget = nativeAddonStatus().target;
			width = visibleWidth("VibeArbor 日本語", 4);
			highlighted = highlightCode("const x = 42;", "ts", {
				comment: "\x1b[90m",
				keyword: "\x1b[35m",
				function: "\x1b[34m",
				variable: "\x1b[37m",
				string: "\x1b[32m",
				number: "\x1b[33m",
				type: "\x1b[36m",
				operator: "\x1b[37m",
				punctuation: "\x1b[37m",
				inserted: "\x1b[32m",
				deleted: "\x1b[31m",
			});
			const diffs = diffWords("const a = 1;", "const b = 2;");
			diffCount = Array.isArray(diffs) ? diffs.length : 0;
		}

		let capturedANSI = "";
		const probeDriver = createInteractiveDriver({
			columns: 80,
			rows: 24,
			dark: true,
			onOutput: chunk => {
				capturedANSI += chunk;
			},
		});
		const probeFrame = new AppFrame({
			version: OMP_VERSION,
			shape: "rounded",
			quiet: false,
			intro: false,
			terminal: { native: false, driver: probeDriver.options },
		});
		await probeFrame.start({ resizeScrollback: "preserve" });
		await new Promise(r => setTimeout(r, 20));
		await probeFrame.shell.stop();
		probeDriver.dispose();

		return {
			ompVersion: OMP_VERSION,
			wasmLoaded: this.#wasmLoaded,
			wasmTarget,
			visibleWidth: width,
			highlightLength: highlighted.length,
			highlightHasANSI: highlighted.includes("\x1b["),
			diffCount,
			tuiOutputBytes: capturedANSI.length,
			tuiHasANSI: capturedANSI.includes("\x1b["),
			tuiContainsBrand: capturedANSI.includes(OMP_VERSION) || capturedANSI.includes("oh-my-pi"),
		};
	}

	#onSessionEvent(event: AgentSessionEvent): void {
		switch (event.type) {
			case "agent_start":
				this.#status = "running";
				this.bridge.post({ type: "agent.event", eventType: "agent_start" });
				break;
			case "message_start":
				if (event.message.role === "assistant") {
					const id = `a-${++this.#seq}`;
					this.#activeAssistantEntryId = id;
					this.#emittedUsageForActiveTurn = false;
					this.bridge.post({ type: "agent.event", eventType: "assistant_start", id });
				}
				break;
			case "message_update": {
				const id = this.#activeAssistantEntryId;
				if (!id) break;
				const ev = event.assistantMessageEvent;
				if (ev.type === "text_delta") {
					const text = extractAssistantText(event.message);
					if (text) this.#pendingTurnReply?.onText(text);
					this.bridge.post({
						type: "agent.event",
						eventType: "text_delta",
						id,
						delta: ev.delta,
						text,
					});
				} else if (ev.type === "thinking_delta") {
					const thinking = extractAssistantThinking(event.message);
					this.bridge.post({
						type: "agent.event",
						eventType: "thinking_delta",
						id,
						delta: ev.delta,
						thinking,
					});
				}
				break;
			}
			case "message_end":
				if (event.message.role === "assistant") {
					const text = extractAssistantText(event.message);
					const errMsg = (event.message as any).errorMessage;
					if (text) this.#pendingTurnReply?.onText(text);
					if (errMsg) this.#pendingTurnReply?.onError(String(errMsg));

					const usage = (event.message as any).usage;
					if (!this.#emittedUsageForActiveTurn && usage && (usage.totalTokens > 0 || usage.input > 0 || usage.output > 0)) {
						this.bridge.post({
							type: "agent.event",
							eventType: "usage_update",
							usage: {
								inputTokens: usage.input ?? 0,
								outputTokens: usage.output ?? 0,
								cacheReadTokens: usage.cacheRead ?? 0,
								cacheWriteTokens: usage.cacheWrite ?? 0,
								reasoningTokens: usage.reasoningTokens ?? 0,
								...(usage.cost?.total !== undefined ? { costUsd: usage.cost.total } : {}),
							},
						});
					}

					if (this.#activeAssistantEntryId) {
						const id = this.#activeAssistantEntryId;
						this.bridge.post({
							type: "agent.event",
							eventType: "assistant_end",
							id,
							text,
							stopReason: (event.message as any).stopReason ?? "stop",
							...(errMsg ? { errorMessage: String(errMsg) } : {}),
						});
						this.#activeAssistantEntryId = null;
					}
					this.#pastelStatusline?.notifyTurnEnded();
				}
				break;
			case "tool_execution_start":
				this.bridge.post({
					type: "agent.event",
					eventType: "tool_start",
					toolCallId: event.toolCallId,
					toolName: event.toolName,
					argsJSON: JSON.stringify(event.args ?? {}),
				});
				break;
			case "tool_execution_end": {
				const summary = event.result?.content?.[0]?.text ?? "";
				const diffPatch = event.result?.details?.diffPatch;
				const isError = Boolean(event.isError || event.result?.details?.ok === false);
				this.bridge.post({
					type: "agent.event",
					eventType: "tool_end",
					toolCallId: event.toolCallId,
					toolName: event.toolName,
					summary,
					...(diffPatch !== undefined ? { diffPatch } : {}),
					isError,
				});
				break;
			}
			case "model_changed": {
				const model = this.session?.model ?? this.agent?.state.model;
				if (model) {
					this.#providerId = model.provider;
					this.#modelId = model.id;
					modelRegistryShim.setSelectedModelSilently(model.provider, model.id);
					this.bridge.post({
						type: "agent.event",
						eventType: "model_changed",
						providerId: model.provider,
						modelId: model.id,
					});
				}
				this.#pastelStatusline?.refresh();
				break;
			}
			case "agent_end":
				this.#status = this.#permissionOrder.length > 0 ? "waitingPermission" : "idle";
				this.bridge.post({ type: "agent.event", eventType: "agent_end" });
				this.#pastelStatusline?.notifyTurnEnded();
				void (async () => {
					try {
						await this.sessionManager?.flush?.().catch(() => {});
						await this.settings?.flush?.().catch(() => {});
						await this.flushVfsWrites();
					} catch {
						// Non-fatal: keep turn completion clean even if a flush fails.
					}
				})();
				break;
		}
	}
}

function attachGlobalRuntime(): void {
	if (typeof g.window === "undefined") return;
	const runtime = new OmpAgentRuntime();
	setDefaultHostBridge(runtime.bridge);
	(g as Record<string, unknown>).__vibearborLaunchStatsDashboard = (opts?: { port?: number }) =>
		runtime.bridge.requestLaunchStatsDashboard(opts);
	g.__vaOmpReceive = handleHostMessage;
	g.__vaOmp = {
		status: () => runtime.status(),
		sendPrompt: (args: any) => runtime.sendPrompt(args),
		steer: (text: string) => runtime.steer(text),
		cancel: () => runtime.cancel(),
		clear: () => runtime.clear(),
		startTUI: (args: any) => runtime.startTUI(args),
		stopTUI: () => runtime.stopTUI(),
		sendTUIInput: (data: string) => runtime.sendTUIInput(data),
		getTUIDraft: () => runtime.tui.draft(),
		getTUIDebugState: () => ({
			tuiRunning: runtime.status().tuiRunning,
			draft: runtime.tui.draft(),
			composerFocused: Boolean(runtime.mode && runtime.mode.shell.focused() === runtime.mode.composer.field),
		}),
		resizeTUI: (cols: number, rows: number) => runtime.resizeTUI(cols, rows),
		setTheme: (dark: boolean) => runtime.setTheme(dark),
		setWorkspaceFiles: (files: string[]) => runtime.setWorkspaceFiles(files),
		setPermissionState: (text: string | null) => runtime.setPermissionState(text),
		resolvePermission: (permissionId: string, decision: PermissionDecision) =>
			runtime.resolvePermission(permissionId, decision),
		flushVfsWrites: () => runtime.flushVfsWrites(),
		smokeCheck: () => runtime.smokeCheck(),
		hasHostDefaultStreamFn: () => typeof getHostDefaultStreamFn() === "function",
		getToolNames: () => (runtime.agent?.state.tools ?? []).map((t: any) => String(t.name)),
		probeStreamSimpleDispatch: async () => {
			const msg = await completeSimple(
				makeFallbackModel("m9-smoke-probe", "probe"),
				{ messages: [{ role: "user", content: "ping", timestamp: Date.now() }] },
			);
			return {
				stopReason: msg.stopReason,
				errorMessage: msg.errorMessage ?? null,
			};
		},
		shellReservedCommandNames: () => shellReservedCommandNames(),
		modelRegistryShim,
		getProviders: () => modelRegistryShim.getProviders(),
		selectModel: (providerId: string, modelId: string) => modelRegistryShim.selectModel(providerId, modelId),
		getEffectiveConfig: () => runtime.getEffectiveConfig(),
		applyOmpConfig: (config: OmpConfigSyncPayload) => runtime.applyOmpConfig(config),
		setApprovalModeOverride: (mode: string | null) => runtime.setApprovalModeOverride(mode),
		getVcsSnapshot,
		refreshVcsSnapshot,
		agentsList: (params?: Record<string, unknown>) => runtime.bridge.agentsList(params),
		agentsSpawn: (params: Record<string, unknown>) => runtime.bridge.agentsSpawn(params),
		agentsSend: (params: Record<string, unknown>) => runtime.bridge.agentsSend(params),
		agentsClose: (params: Record<string, unknown>) => runtime.bridge.agentsClose(params),
		agentsSnapshot: (params?: Record<string, unknown>) => runtime.bridge.agentsSnapshot(params),
	};
	g.__vaOmpVfs = {
		hydrateVfs,
		applyExternalChange,
		flushVfsWrites,
		handleVfsResult,
		handleHostMessage,
		setVfsBridgeConfig,
		setVfsErrorHandler,
		setVfsRootAliases,
		hydrateOmpKV,
		flushOmpStores,
		vfsStore,
	};
	void runtime.init();
}

attachGlobalRuntime();

export const StatusLineHost = statusLineHost;
export const SessionIndex = SessionIndexMod.SessionIndex;
export const VfsFileHandle = nodeFs.VfsFileHandle;
export const vfsFsPromises = nodeFs.promises;
export const vfsNodeFs = nodeFs;
export const bunJsonlShim = bunStubs.JSONL;

export {
	AgentSession,
	AgentStorage,
	AppFrame,
	BUILTIN_SLASH_COMMANDS,
	BridgeMcpHostAccess,
	BridgeTunnel,
	DIRECT_STREAM_DISABLED_MSG,
	EditStore,
	HistoryStorage,
	HostBridge,
	InteractiveMode,
	MCPManager,
	ModelRegistryShim,
	NATIVE_KEYCHAIN_SENTINEL,
	PastelStatuslineController,
	STDIO_UNAVAILABLE_ERROR,
	SessionManager,
	Settings,
	applyExternalChange,
	cfgSessionWorktreeScope,
	complete,
	completeSimple,
	createInteractiveDriver,
	createMcpHostAccess,
	flushOmpStores,
	flushVfsWrites,
	getAgentDir,
	getDefaultHostBridge,
	getHostDefaultStreamFn,
	getSessionsDir,
	getVcsSnapshot,
	getVfsBridgeConfig,
	handleVfsResult,
	holdSharedMcp,
	hydrateOmpKV,
	hydrateVfs,
	loadSkills,
	mcpHostAccess,
	modelRegistryShim,
	piAiBarrelShim,
	refreshVcsSnapshot,
	resetVcsForTest,
	resetVfsForTest,
	setAgentDir,
	setDefaultHostBridge,
	setHostDefaultStreamFn,
	setOmpStoreTransport,
	setVcsBridge,
	setVcsSyncFallback,
	setVfsBridgeConfig,
	setVfsErrorHandler,
	setVfsRootAliases,
	setVfsSyncFallback,
	setVfsTransport,
	settings,
	shellReservedCommandNames,
	statusLineHost,
	stream,
	streamSimple,
	updateVcsSnapshot,
	vcsShim,
	vfsStore,
	warmHighlighter,
	type AgentsResult,
	type HostDefaultStreamFn,
	type HostProviderEntry,
	type HostTransport,
	type ModelConfigInput,
	type NormalizedModelOverride,
	type OmpApprovalMode,
	type OmpConfigSyncPayload,
	type OmpModelOverrideCost,
	type OmpModelOverrideEntry,
	type OmpStatuslineConfigPayload,
	type OmpStatuslinePreset,
	type OmpVcsSnapshot,
	type OpenRouterKeyInfoReply,
	type PermissionDecision,
	type ProvidersSyncPayload,
	type SanitizedHostProvider,
	type StatuslinePreset,
	type StatuslineRuntimeConfig,
	type StreamUsageEvent,
	type VcsGitResult,
	type VfsErrorEvent,
	type VfsErrorHandler,
};
