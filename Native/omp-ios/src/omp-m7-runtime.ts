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
import {
	HostBridge,
	getDefaultHostBridge,
	setDefaultHostBridge,
	type AgentsResult,
	type HostProviderEntry,
	type HostTransport,
	type OmpVcsSnapshot,
	type PermissionDecision,
	type ProvidersSyncPayload,
	type StreamUsageEvent,
	type VcsGitResult,
} from "./host-bridge";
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
import { OmpAgentRuntime } from "./omp-runtime";

import { Settings, settings } from "@oh-my-pi/pi-coding-agent/config/settings";
import { loadSkills } from "@oh-my-pi/pi-coding-agent/extensibility/skills";
import { MCPManager } from "@oh-my-pi/pi-coding-agent/mcp/manager";
import { statusLineHost } from "@oh-my-pi/pi-coding-agent/modes/status-line-host";
import { AgentSession } from "@oh-my-pi/pi-coding-agent/session/agent-session";
import { SessionManager } from "@oh-my-pi/pi-coding-agent/session/session-manager";
import { BUILTIN_SLASH_COMMANDS } from "@oh-my-pi/pi-coding-agent/slash-commands/builtin-registry";

// Route Bun.file / Bun.write through VFS in both WKWebView and headless M7 tests,
// and upgrade polyfilled globalThis.Bun with real YAML, JSONC, and pure-JS crypto.
const g = globalThis as any;
if (g.Bun) {
	g.Bun.file = bunStubs.file;
	g.Bun.write = bunStubs.write;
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

const prevHostReceive: ((payload: Record<string, unknown>) => void) | null =
	typeof g.__vaOmpReceive === "function" ? g.__vaOmpReceive : null;

function handleHostMessage(payload: Record<string, unknown>): void {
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

	if (prevHostReceive) {
		prevHostReceive(payload);
	} else {
		getDefaultHostBridge().receive(payload);
	}
}

g.__vaOmpReceive = handleHostMessage;

export const StatusLineHost = statusLineHost;
export const SessionIndex = SessionIndexMod.SessionIndex;

export {
	AgentSession,
	AgentStorage,
	BUILTIN_SLASH_COMMANDS,
	BridgeMcpHostAccess,
	BridgeTunnel,
	HistoryStorage,
	HostBridge,
	MCPManager,
	ModelRegistryShim,
	NATIVE_KEYCHAIN_SENTINEL,
	OmpAgentRuntime,
	STDIO_UNAVAILABLE_ERROR,
	SessionManager,
	Settings,
	applyExternalChange,
	createMcpHostAccess,
	flushOmpStores,
	flushVfsWrites,
	getDefaultHostBridge,
	getVcsSnapshot,
	getVfsBridgeConfig,
	handleHostMessage,
	handleVfsResult,
	holdSharedMcp,
	hydrateOmpKV,
	hydrateVfs,
	loadSkills,
	mcpHostAccess,
	modelRegistryShim,
	refreshVcsSnapshot,
	resetVcsForTest,
	resetVfsForTest,
	setDefaultHostBridge,
	setOmpStoreTransport,
	setVcsBridge,
	setVcsSyncFallback,
	setVfsBridgeConfig,
	setVfsErrorHandler,
	setVfsRootAliases,
	setVfsSyncFallback,
	setVfsTransport,
	settings,
	statusLineHost,
	updateVcsSnapshot,
	vcsShim,
	vfsStore,
	type AgentsResult,
	type HostProviderEntry,
	type HostTransport,
	type OmpVcsSnapshot,
	type PermissionDecision,
	type ProvidersSyncPayload,
	type SanitizedHostProvider,
	type StreamUsageEvent,
	type VcsGitResult,
	type VfsErrorEvent,
	type VfsErrorHandler,
};

if (typeof g.window !== "undefined") {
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
	};
	if (g.__vaOmp && typeof g.__vaOmp === "object") {
		Object.assign(g.__vaOmp, {
			modelRegistryShim,
			getProviders: () => modelRegistryShim.getProviders(),
			selectModel: (providerId: string, modelId: string) => modelRegistryShim.selectModel(providerId, modelId),
			getVcsSnapshot,
			refreshVcsSnapshot,
			resolvePermission: (permissionId: string, decision: PermissionDecision) =>
				getDefaultHostBridge().resolvePermission(permissionId, decision),
			agentsList: (params?: Record<string, unknown>) => getDefaultHostBridge().agentsList(params),
			agentsSpawn: (params: Record<string, unknown>) => getDefaultHostBridge().agentsSpawn(params),
			agentsSend: (params: Record<string, unknown>) => getDefaultHostBridge().agentsSend(params),
			agentsClose: (params: Record<string, unknown>) => getDefaultHostBridge().agentsClose(params),
			agentsSnapshot: (params?: Record<string, unknown>) => getDefaultHostBridge().agentsSnapshot(params),
		});
	}
}
