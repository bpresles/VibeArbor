import { MCPTransportError } from "../../vendor/oh-my-pi/packages/coding-agent/src/mcp/errors";
import {
	mcpIdentity,
	type McpAttachment,
	type McpAttachRequest,
	type McpEra,
	type McpHostAccess,
	type McpResolveResult,
	type McpServerSpec,
	type McpTunnel,
} from "../../vendor/oh-my-pi/packages/coding-agent/src/mcp/host/contract";
import { getDefaultHostBridge, type HostBridge, type McpResolveSpecPayload } from "../src/host-bridge";

export const STDIO_UNAVAILABLE_ERROR =
	"Local stdio MCP servers are unavailable on iPadOS (App Store sandbox). Use an HTTP Streamable or SSE endpoint.";

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();
let tunnelSeq = 0;

function assertRemoteSpec(spec: McpServerSpec): asserts spec is Exclude<McpServerSpec, { transport: "stdio" }> {
	if (spec.transport === "stdio") {
		throw new MCPTransportError({
			transport: "stdio",
			stage: "connect",
			failure: "connect",
			message: STDIO_UNAVAILABLE_ERROR,
			retryable: false,
		});
	}
}

function parseInternalOmpMessage(line: string): { id?: string | number } | null {
	if (!line.startsWith("{")) return null;
	try {
		const parsed = JSON.parse(line) as unknown;
		if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
		const record = parsed as Record<string, unknown>;
		if (typeof record.method !== "string" || !record.method.startsWith("omp/")) return null;
		const id = typeof record.id === "string" || typeof record.id === "number" ? record.id : undefined;
		return { id };
	} catch {
		return null;
	}
}

/**
 * In-memory `McpTunnel` backed by `HostBridge` (`mcp.send` / `mcp.detach` <-> `mcp.data` / `mcp.close`).
 * Buffers any frames received before `start()` is called, per the `McpTunnel` contract.
 */
export class BridgeTunnel implements McpTunnel {
	readonly #bridge: HostBridge;
	readonly #tunnelId: string;
	#onData: ((chunk: Uint8Array) => void) | null = null;
	#onClose: ((reason: string | null) => void) | null = null;
	#pendingChunks: Uint8Array[] = [];
	#pendingCloseReason: string | null | undefined = undefined;
	#started = false;
	#closed = false;
	#unsub: (() => void) | null = null;

	constructor(bridge: HostBridge, tunnelId: string) {
		this.#bridge = bridge;
		this.#tunnelId = tunnelId;
		this.#unsub = bridge.onMcpTunnel(tunnelId, {
			onData: (data: string) => {
				this.#deliverFrame(data);
			},
			onClose: (reason?: string) => {
				if (this.#closed) return;
				this.#closed = true;
				this.#unsub = null;
				const normalizedReason = reason ?? null;
				if (this.#started && this.#onClose) {
					this.#onClose(normalizedReason);
				} else {
					this.#pendingCloseReason = normalizedReason;
				}
			},
		});
	}

	get tunnelId(): string {
		return this.#tunnelId;
	}

	#deliverFrame(data: string): void {
		if (this.#closed) return;
		const framed = data.endsWith("\n") ? data : `${data}\n`;
		const bytes = textEncoder.encode(framed);
		if (this.#started && this.#onData) {
			this.#onData(bytes);
		} else {
			this.#pendingChunks.push(bytes);
		}
	}

	send(data: string | Uint8Array): boolean {
		if (this.#closed) return false;
		const payload = typeof data === "string" ? data : textDecoder.decode(data);
		const lines = payload.split("\n");
		const forwardLines: string[] = [];
		let intercepted = false;

		for (const line of lines) {
			const trimmed = line.trim();
			if (!trimmed) continue;
			const internal = parseInternalOmpMessage(trimmed);
			if (internal) {
				intercepted = true;
				if (internal.id !== undefined) {
					const reply = JSON.stringify({ jsonrpc: "2.0", id: internal.id, result: {} });
					queueMicrotask(() => this.#deliverFrame(reply));
				}
				continue;
			}
			forwardLines.push(line);
		}

		if (intercepted) {
			if (forwardLines.length === 0) return true;
			this.#bridge.mcpSend(this.#tunnelId, `${forwardLines.join("\n")}\n`);
			return true;
		}

		this.#bridge.mcpSend(this.#tunnelId, payload);
		return true;
	}

	drained(): Promise<void> {
		return Promise.resolve();
	}

	start(onData: (chunk: Uint8Array) => void, onClose: (reason: string | null) => void): void {
		if (this.#started) return;
		this.#started = true;
		this.#onData = onData;
		this.#onClose = onClose;

		if (this.#pendingChunks.length > 0) {
			const chunks = this.#pendingChunks.splice(0, this.#pendingChunks.length);
			for (const chunk of chunks) onData(chunk);
		}
		if (this.#pendingCloseReason !== undefined) {
			const reason = this.#pendingCloseReason;
			this.#pendingCloseReason = undefined;
			onClose(reason);
		}
	}

	close(): void {
		if (this.#closed) return;
		this.#closed = true;
		this.#unsub?.();
		this.#unsub = null;
		this.#pendingChunks.length = 0;
		this.#pendingCloseReason = undefined;
		this.#bridge.mcpDetach(this.#tunnelId);
	}
}

/**
 * iPadOS `McpHostAccess` bridging HTTP Streamable and SSE MCP servers to native Swift (`URLSession`).
 * `stdio` servers are rejected immediately before any IPC message is sent.
 */
export class BridgeMcpHostAccess implements McpHostAccess {
	readonly shared = false;
	readonly #explicitBridge: HostBridge | undefined;
	readonly #reconnectListeners = new Set<() => void>();

	constructor(bridge?: HostBridge) {
		this.#explicitBridge = bridge;
	}

	#bridge(): HostBridge {
		return this.#explicitBridge ?? getDefaultHostBridge();
	}

	async resolve(spec: McpServerSpec, signal?: AbortSignal): Promise<McpResolveResult> {
		assertRemoteSpec(spec);
		signal?.throwIfAborted();

		const serverId = mcpIdentity(spec);
		const ext = spec as McpServerSpec & {
			headerKeychainTags?: Record<string, string>;
			isLANEndpoint?: boolean;
			allowPlaintextLAN?: boolean;
		};
		const payload: McpResolveSpecPayload = {
			transport: spec.transport,
			url: spec.url,
			headers: spec.headers,
			...(ext.headerKeychainTags ? { headerKeychainTags: ext.headerKeychainTags } : {}),
			...(ext.isLANEndpoint !== undefined ? { isLANEndpoint: ext.isLANEndpoint } : {}),
			...(ext.allowPlaintextLAN !== undefined ? { allowPlaintextLAN: ext.allowPlaintextLAN } : {}),
		};

		const reply = await this.#bridge().mcpResolve(serverId, payload, signal);
		if (!reply.ok) {
			throw new MCPTransportError({
				transport: "http",
				stage: "connect",
				failure: "connect",
				message: reply.error || "MCP server resolve failed",
				retryable: false,
			});
		}

		const era: McpEra = reply.transport === "sse" ? "legacy" : "modern";
		return { era };
	}

	async attach(request: McpAttachRequest, signal?: AbortSignal): Promise<McpAttachment> {
		assertRemoteSpec(request.spec);
		signal?.throwIfAborted();

		const bridge = this.#bridge();
		const serverId = mcpIdentity(request.spec);
		const tunnelId = `mcp-tun-${++tunnelSeq}`;
		const tunnel = new BridgeTunnel(bridge, tunnelId);

		try {
			const reply = await bridge.mcpAttach(serverId, tunnelId, signal);
			if (!reply.ok) {
				throw new MCPTransportError({
					transport: "http",
					stage: "connect",
					failure: "connect",
					message: reply.error || "MCP tunnel attach failed",
					retryable: true,
				});
			}
			return {
				tunnel,
				release: () => {
					tunnel.close();
				},
			};
		} catch (error) {
			tunnel.close();
			throw error;
		}
	}

	onReconnect(sink: () => void): () => void {
		this.#reconnectListeners.add(sink);
		return () => {
			this.#reconnectListeners.delete(sink);
		};
	}

	notifyReconnect(): void {
		for (const sink of this.#reconnectListeners) sink();
	}
}

const defaultAccess = new BridgeMcpHostAccess();

export function createMcpHostAccess(bridge?: HostBridge): McpHostAccess {
	return new BridgeMcpHostAccess(bridge);
}

/** Shared daemon MCP is unavailable on iPadOS; hold is a clean no-op. */
export function holdSharedMcp(_enabled: boolean): { set(enabled: boolean): void; release(): void } {
	return {
		set() {},
		release() {},
	};
}

export async function mcpHostAccess(): Promise<McpHostAccess> {
	return defaultAccess;
}
