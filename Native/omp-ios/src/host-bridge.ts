import { createAssistantMessageEventStream } from "@oh-my-pi/pi-ai/utils/event-stream";
import type { AssistantMessage, Context, Model, SimpleStreamOptions, ToolCall } from "@oh-my-pi/pi-ai";

export type HostStreamFn = (
	model: Model,
	context: Context,
	options?: SimpleStreamOptions,
) => ReturnType<typeof createAssistantMessageEventStream>;

export type HostTransport = (message: Record<string, unknown>) => void;

export type PermissionDecision = "allowOnce" | "allowSession" | "deny";

export interface ToolExecutionBridgeResult {
	ok: boolean;
	outputSummary: string;
	diffPatch?: string;
	isError?: boolean;
	title?: string;
}

export interface StreamUsageInfo {
	inputTokens: number;
	outputTokens: number;
	cacheReadTokens: number;
	cacheWriteTokens: number;
	reasoningTokens?: number;
	durationMs?: number;
	ttftMs?: number;
}

export type ExtendedAssistantUsage = AssistantMessage["usage"] & {
	durationMs?: number;
	ttftMs?: number;
};

export interface StreamUsageEvent {
	streamId: string;
	provider: string;
	modelId: string;
	usage: ExtendedAssistantUsage;
	durationMs?: number;
	ttftMs?: number;
}

export interface McpResolveSpecPayload {
	transport: string;
	url?: string;
	headers?: Record<string, string>;
	headerKeychainTags?: Record<string, string>;
	isLANEndpoint?: boolean;
	allowPlaintextLAN?: boolean;
}

export interface McpResolvedReply {
	requestId: string;
	ok: boolean;
	error?: string;
	transport?: string;
	sessionId?: string;
}

export interface McpAttachedReply {
	requestId: string;
	tunnelId: string;
	ok: boolean;
	error?: string;
}

export interface McpTunnelHandlers {
	onData: (data: string) => void;
	onClose: (reason?: string) => void;
}

export interface OmpVcsWorktreeSnapshot {
	path: string;
	branch: string | null;
	headSha: string | null;
	isMain: boolean;
}

export interface OmpVcsSnapshot {
	repoRoot: string;
	branch: string | null;
	headShortSha: string | null;
	dirtyCount: number;
	stagedCount: number;
	ahead: number;
	behind: number;
	worktrees: OmpVcsWorktreeSnapshot[];
	updatedAtMs: number;
}

export interface VcsGitResult {
	requestId: string;
	exitCode: number;
	stdout: string;
	stderr: string;
}

export interface HostDiscoveredModel {
	id: string;
	name?: string;
	contextWindow?: number;
	maxTokens?: number;
	reasoning?: boolean;
	vision?: boolean;
	inputCostPerMillion?: number;
	outputCostPerMillion?: number;
	cacheReadCostPerMillion?: number;
	cacheWriteCostPerMillion?: number;
}

export interface HostProviderEntry {
	id: string;
	kind: string;
	displayName: string;
	baseURL: string;
	defaultModel: string;
	models: string[];
	modelCatalog?: HostDiscoveredModel[];
	isLANEndpoint: boolean;
	hasKey: boolean;
}

export interface ProvidersSyncPayload {
	providers: HostProviderEntry[];
	selectedProviderId: string | null;
	selectedModelId?: string | null;
}

export interface OmpModelOverrideCost {
	input?: number;
	output?: number;
	cacheRead?: number;
	cacheWrite?: number;
}

export interface OmpModelOverrideEntry {
	contextWindow?: number;
	maxTokens?: number;
	reasoning?: boolean;
	cost?: OmpModelOverrideCost;
	inputCostPerMillion?: number;
	outputCostPerMillion?: number;
	cacheReadCostPerMillion?: number;
	cacheWriteCostPerMillion?: number;
	compactionThreshold?: string | number | null;
}

export type OmpStatuslinePreset = "pastelOpenRouter" | "compactIPadSplit" | "minimal" | "hidden";

export type OmpApprovalMode = "always-ask" | "always-ask-cached" | "write" | "yolo";

export type OmpComposerShape =
	| "band"
	| "box"
	| "claude"
	| "pi"
	| "borderless"
	| "rule"
	| "field"
	| "rail";

export interface OmpStatuslineConfigPayload {
	enabled?: boolean;
	preset?: OmpStatuslinePreset;
	openRouterWeeklyLimitUSD?: number | null;
	openRouterMonthlyLimitUSD?: number | null;
}

export interface OmpConfigSyncPayload {
	modelRoles?: Record<string, string>;
	enabledModels?: string[];
	modelProviderOrder?: string[];
	modelOverrides?: Record<string, Record<string, OmpModelOverrideEntry>>;
	compactionModelThresholds?: Record<string, string | number | null>;
	darkTheme?: string;
	lightTheme?: string;
	composerShape?: OmpComposerShape | string;
	symbolPreset?: string;
	hideThinkingBlock?: boolean;
	sessionWarnCost?: number | null;
	sessionMaxCost?: number | null;
	agentSoftRequestBudget?: Record<string, number>;
	disabledAgents?: string[];
	approvalMode?: OmpApprovalMode | string;
	statusline?: OmpStatuslineConfigPayload;
	reloadDiscovery?: boolean;
}

export interface AgentsResult {
	requestId: string;
	ok: boolean;
	error?: string;
	data?: unknown;
}

export interface OpenRouterKeyInfoReply {
	ok: boolean;
	status: number;
	data: Record<string, unknown> | null;
	error: string | null;
}

interface PendingStream {
	stream: ReturnType<typeof createAssistantMessageEventStream>;
	model: Model;
	partial: AssistantMessage;
	textIndex: number | null;
	textBuffer: string;
	toolCalls: ToolCall[];
	settled: boolean;
}

interface PendingRpc<T> {
	resolve: (result: T) => void;
	reject: (err: Error) => void;
}

function emptyUsage() {
	return {
		input: 0,
		output: 0,
		cacheRead: 0,
		cacheWrite: 0,
		totalTokens: 0,
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
	};
}

function serializeMessages(messages: Context["messages"]): Array<Record<string, unknown>> {
	return messages.map(msg => {
		if (msg.role === "user") {
			const content = typeof msg.content === "string"
				? msg.content
				: msg.content.filter(b => b.type === "text").map(b => (b as { text: string }).text).join("\n");
			return { role: "user", content };
		}
		if (msg.role === "assistant") {
			const textParts: string[] = [];
			const toolCalls: Array<{ id: string; name: string; argumentsJSON: string }> = [];
			for (const block of msg.content) {
				if (block.type === "text") textParts.push(block.text);
				else if (block.type === "toolCall") {
					toolCalls.push({
						id: block.id,
						name: block.name,
						argumentsJSON: JSON.stringify(block.arguments ?? {}),
					});
				}
			}
			return { role: "assistant", content: textParts.join(""), toolCalls };
		}
		if (msg.role === "toolResult") {
			const content = msg.content.filter(b => b.type === "text").map(b => (b as { text: string }).text).join("\n");
			return {
				role: "tool",
				content,
				toolCallID: msg.toolCallId,
				toolName: msg.toolName,
			};
		}
		return { role: "user", content: "" };
	});
}

function serializeTools(tools: Context["tools"]): Array<Record<string, unknown>> {
	if (!tools) return [];
	return tools.map(tool => ({
		name: tool.name,
		description: tool.description,
		parameters: tool.parameters ?? { type: "object", properties: {} },
	}));
}

function makeCounterId(prefix: string, seq: number): string {
	return `${prefix}-${Date.now().toString(36)}-${seq}`;
}

function finiteNumber(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function defaultHostTransport(payload: Record<string, unknown>): void {
	const handler = (globalThis as any).webkit?.messageHandlers?.vaOmp;
	if (handler && typeof handler.postMessage === "function") {
		handler.postMessage(payload);
	}
}

/**
 * Bidirectional structured bridge between the WKWebView `oh-my-pi` runtime and
 * native Swift (`UnifiedLLMClient` + Keychain + `ACPPermissionPolicy`).
 * Raw API keys NEVER cross this bridge into JavaScript.
 */
export class HostBridge {
	#send: HostTransport;
	#streams = new Map<string, PendingStream>();
	#tools = new Map<string, PendingRpc<ToolExecutionBridgeResult>>();
	#rpcs = new Map<string, PendingRpc<any>>();
	#pendingOpenRouterKeyInfo = new Map<string, PendingRpc<OpenRouterKeyInfoReply>>();
	#mcpTunnels = new Map<string, McpTunnelHandlers>();
	#usageListeners = new Set<(event: StreamUsageEvent) => void>();
	#vcsSnapshotListeners = new Set<(snapshot: OmpVcsSnapshot | null) => void>();
	#providersSyncListeners = new Set<(payload: ProvidersSyncPayload) => void>();
	#agentsChangedListeners = new Set<(snapshot: unknown) => void>();
	#hydrateListeners = new Set<(payload: Record<string, unknown>) => void>();
	#ompConfigSyncListeners = new Set<(payload: OmpConfigSyncPayload) => void>();
	#seq = 0;

	constructor(transport?: HostTransport) {
		this.#send = transport ?? defaultHostTransport;
	}

	setTransport(transport: HostTransport | null): void {
		this.#send = transport ?? defaultHostTransport;
	}

	post(message: Record<string, unknown>): void {
		this.#send(message);
	}

	#callRpc<T>(
		type: string,
		prefix: string,
		payload: Record<string, unknown>,
		signal?: AbortSignal,
	): Promise<T> {
		const requestId = makeCounterId(prefix, ++this.#seq);
		return new Promise<T>((resolve, reject) => {
			if (signal?.aborted) {
				reject(signal.reason instanceof Error ? signal.reason : new Error("Aborted"));
				return;
			}
			const onAbort = () => {
				if (!this.#rpcs.has(requestId)) return;
				this.#rpcs.delete(requestId);
				reject(signal?.reason instanceof Error ? signal.reason : new Error("Aborted"));
			};
			signal?.addEventListener("abort", onAbort, { once: true });

			this.#rpcs.set(requestId, {
				resolve: res => {
					signal?.removeEventListener("abort", onAbort);
					resolve(res);
				},
				reject: err => {
					signal?.removeEventListener("abort", onAbort);
					reject(err);
				},
			});

			this.post({
				...payload,
				type,
				requestId,
			});
		});
	}

	#resolveRpc(requestId: string, value: unknown): boolean {
		const pending = requestId ? this.#rpcs.get(requestId) : undefined;
		if (!pending) return false;
		this.#rpcs.delete(requestId);
		pending.resolve(value);
		return true;
	}

	#rejectRpc(requestId: string, error: Error): boolean {
		const pending = requestId ? this.#rpcs.get(requestId) : undefined;
		if (!pending) return false;
		this.#rpcs.delete(requestId);
		pending.reject(error);
		return true;
	}

	/** Handle an inbound structured message pushed from Swift via `callAsyncJavaScript`. */
	receive(payload: Record<string, unknown>): void {
		if (!payload || typeof payload !== "object") return;
		const type = payload.type;

		if (type === "llm.streamDelta") {
			const pending = this.#streams.get(String(payload.streamId ?? ""));
			if (!pending || pending.settled) return;
			const delta = String(payload.delta ?? "");
			if (pending.textIndex === null) {
				pending.textIndex = pending.partial.content.length;
				pending.partial.content.push({ type: "text", text: "" });
				pending.stream.push({ type: "text_start", contentIndex: pending.textIndex, partial: pending.partial });
			}
			pending.textBuffer += delta;
			(pending.partial.content[pending.textIndex] as { type: "text"; text: string }).text = pending.textBuffer;
			pending.stream.push({
				type: "text_delta",
				contentIndex: pending.textIndex,
				delta,
				partial: pending.partial,
			});
			return;
		}

		if (type === "llm.streamToolCall") {
			const pending = this.#streams.get(String(payload.streamId ?? ""));
			if (!pending || pending.settled) return;
			if (pending.textIndex !== null) {
				pending.stream.push({
					type: "text_end",
					contentIndex: pending.textIndex,
					content: pending.textBuffer,
					partial: pending.partial,
				});
				pending.textIndex = null;
			}
			let parsedArgs: Record<string, unknown> = {};
			try {
				const rawArgs = payload.argumentsJSON;
				parsedArgs = typeof rawArgs === "string" && rawArgs.trim() ? JSON.parse(rawArgs) : {};
			} catch {
				parsedArgs = {};
			}
			const toolCall: ToolCall = {
				type: "toolCall",
				id: String(payload.toolCallId ?? makeCounterId("tc", ++this.#seq)),
				name: String(payload.name ?? ""),
				arguments: parsedArgs,
			};
			const idx = pending.partial.content.length;
			pending.partial.content.push(toolCall);
			pending.toolCalls.push(toolCall);
			pending.stream.push({ type: "toolcall_start", contentIndex: idx, partial: pending.partial });
			pending.stream.push({
				type: "toolcall_delta",
				contentIndex: idx,
				delta: String(payload.argumentsJSON ?? "{}"),
				partial: pending.partial,
			});
			pending.stream.push({
				type: "toolcall_end",
				contentIndex: idx,
				toolCall,
				partial: pending.partial,
			});
			return;
		}

		if (type === "llm.streamUsage") {
			const streamId = String(payload.streamId ?? "");
			const pending = this.#streams.get(streamId);
			if (!pending || pending.settled) return;
			const raw = (payload.usage && typeof payload.usage === "object" ? payload.usage : {}) as Record<string, unknown>;
			const input = finiteNumber(raw.inputTokens) ?? 0;
			const output = finiteNumber(raw.outputTokens) ?? 0;
			const cacheRead = finiteNumber(raw.cacheReadTokens) ?? 0;
			const cacheWrite = finiteNumber(raw.cacheWriteTokens) ?? 0;
			const totalTokens = input + output + cacheRead + cacheWrite;
			const reasoningTokens = finiteNumber(raw.reasoningTokens);
			const durationMs = finiteNumber(raw.durationMs);
			const ttftMs = finiteNumber(raw.ttftMs);

			const rates = pending.model.cost;
			const costInput = ((rates?.input ?? 0) / 1_000_000) * input;
			const costOutput = ((rates?.output ?? 0) / 1_000_000) * output;
			const costCacheRead = ((rates?.cacheRead ?? 0) / 1_000_000) * cacheRead;
			const costCacheWrite = ((rates?.cacheWrite ?? 0) / 1_000_000) * cacheWrite;
			const nextUsage: ExtendedAssistantUsage = {
				input,
				output,
				cacheRead,
				cacheWrite,
				totalTokens,
				...(reasoningTokens !== undefined ? { reasoningTokens } : {}),
				cost: {
					input: costInput,
					output: costOutput,
					cacheRead: costCacheRead,
					cacheWrite: costCacheWrite,
					total: costInput + costOutput + costCacheRead + costCacheWrite,
				},
				...(durationMs !== undefined ? { durationMs } : {}),
				...(ttftMs !== undefined ? { ttftMs } : {}),
			};
			pending.partial.usage = nextUsage;
			if (durationMs !== undefined) (pending.partial as any).duration = durationMs;
			if (ttftMs !== undefined) (pending.partial as any).ttft = ttftMs;
			const event: StreamUsageEvent = {
				streamId,
				provider: pending.model.provider,
				modelId: pending.model.id,
				usage: nextUsage,
				durationMs,
				ttftMs,
			};
			for (const listener of this.#usageListeners) listener(event);
			return;
		}

		if (type === "llm.streamDone") {
			const streamId = String(payload.streamId ?? "");
			const pending = this.#streams.get(streamId);
			if (!pending || pending.settled) return;
			pending.settled = true;
			this.#streams.delete(streamId);
			if (pending.textIndex !== null) {
				pending.stream.push({
					type: "text_end",
					contentIndex: pending.textIndex,
					content: pending.textBuffer,
					partial: pending.partial,
				});
				pending.textIndex = null;
			}
			const stopReason = pending.toolCalls.length > 0 ? "toolUse" : "stop";
			pending.partial.stopReason = stopReason;
			pending.stream.push({ type: "done", reason: stopReason, message: pending.partial });
			return;
		}

		if (type === "llm.streamError") {
			const streamId = String(payload.streamId ?? "");
			const pending = this.#streams.get(streamId);
			if (!pending || pending.settled) return;
			pending.settled = true;
			this.#streams.delete(streamId);
			const aborted = Boolean(payload.aborted);
			const errMessage = String(payload.message ?? "LLM stream error");
			pending.partial.stopReason = aborted ? "aborted" : "error";
			pending.partial.errorMessage = errMessage;
			pending.stream.push({
				type: "error",
				reason: aborted ? "aborted" : "error",
				error: pending.partial,
			});
			return;
		}

		if (type === "tool.result") {
			const requestId = String(payload.requestId ?? "");
			const pending = this.#tools.get(requestId);
			if (!pending) return;
			this.#tools.delete(requestId);
			pending.resolve({
				ok: Boolean(payload.ok),
				outputSummary: String(payload.outputSummary ?? ""),
				diffPatch: typeof payload.diffPatch === "string" ? payload.diffPatch : undefined,
				isError: Boolean(payload.isError ?? !payload.ok),
				title: typeof payload.title === "string" ? payload.title : undefined,
			});
			return;
		}

		if (type === "mcp.resolved") {
			const requestId = String(payload.requestId ?? "");
			this.#resolveRpc(requestId, {
				requestId,
				ok: Boolean(payload.ok),
				error: typeof payload.error === "string" ? payload.error : undefined,
				transport: typeof payload.transport === "string" ? payload.transport : undefined,
				sessionId: typeof payload.sessionId === "string" ? payload.sessionId : undefined,
			} satisfies McpResolvedReply);
			return;
		}

		if (type === "mcp.attached") {
			const requestId = String(payload.requestId ?? "");
			this.#resolveRpc(requestId, {
				requestId,
				tunnelId: String(payload.tunnelId ?? ""),
				ok: Boolean(payload.ok),
				error: typeof payload.error === "string" ? payload.error : undefined,
			} satisfies McpAttachedReply);
			return;
		}

		if (type === "mcp.data") {
			const tunnelId = String(payload.tunnelId ?? "");
			const handlers = this.#mcpTunnels.get(tunnelId);
			handlers?.onData(String(payload.data ?? ""));
			return;
		}

		if (type === "mcp.close") {
			const tunnelId = String(payload.tunnelId ?? "");
			const handlers = this.#mcpTunnels.get(tunnelId);
			if (handlers) {
				this.#mcpTunnels.delete(tunnelId);
				handlers.onClose(typeof payload.reason === "string" ? payload.reason : undefined);
			}
			return;
		}

		if (type === "vcs.snapshot") {
			const snapshot = (payload.snapshot && typeof payload.snapshot === "object" ? payload.snapshot : null) as OmpVcsSnapshot | null;
			const requestId = typeof payload.requestId === "string" ? payload.requestId : "";
			for (const listener of this.#vcsSnapshotListeners) listener(snapshot);
			if (requestId) this.#resolveRpc(requestId, snapshot);
			return;
		}

		if (type === "vcs.gitResult") {
			const requestId = String(payload.requestId ?? "");
			this.#resolveRpc(requestId, {
				requestId,
				exitCode: typeof payload.exitCode === "number" ? payload.exitCode : 1,
				stdout: String(payload.stdout ?? ""),
				stderr: String(payload.stderr ?? ""),
			} satisfies VcsGitResult);
			return;
		}

		if (type === "providers.sync") {
			const rawSelectedModelId = typeof payload.selectedModelId === "string" ? payload.selectedModelId.trim() : "";
			const syncPayload: ProvidersSyncPayload = {
				providers: Array.isArray(payload.providers) ? (payload.providers as HostProviderEntry[]) : [],
				selectedProviderId: typeof payload.selectedProviderId === "string" ? payload.selectedProviderId : null,
				selectedModelId: rawSelectedModelId || null,
			};
			for (const listener of this.#providersSyncListeners) listener(syncPayload);
			return;
		}

		if (type === "agents.result") {
			const requestId = String(payload.requestId ?? "");
			this.#resolveRpc(requestId, {
				requestId,
				ok: Boolean(payload.ok),
				error: typeof payload.error === "string" ? payload.error : undefined,
				data: payload.data,
			} satisfies AgentsResult);
			return;
		}

		if (type === "agents.changed") {
			for (const listener of this.#agentsChangedListeners) listener(payload.snapshot);
			return;
		}

		if (type === "openrouter.keyInfoResult") {
			const requestId = String(payload.requestId ?? "");
			const pending = requestId ? this.#pendingOpenRouterKeyInfo.get(requestId) : undefined;
			if (!pending) return;
			this.#pendingOpenRouterKeyInfo.delete(requestId);
			let data: Record<string, unknown> | null = null;
			if (typeof payload.json === "string" && payload.json.trim()) {
				try {
					const parsed = JSON.parse(payload.json);
					if (parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)) {
						data = parsed as Record<string, unknown>;
					}
				} catch {
					data = null;
				}
			}
			pending.resolve({
				ok: Boolean(payload.ok),
				status: typeof payload.status === "number" ? payload.status : 0,
				data,
				error: typeof payload.error === "string" ? payload.error : null,
			});
			return;
		}

		if (type === "omp.configSync") {
			const { type: _type, ...rest } = payload;
			const configPayload = rest as unknown as OmpConfigSyncPayload;
			for (const listener of this.#ompConfigSyncListeners) listener(configPayload);
			return;
		}

		if (type === "runtime.hydrate") {
			for (const listener of this.#hydrateListeners) listener(payload);
			return;
		}

		if (type === "stats.launchResult") {
			const requestId = String(payload.requestId ?? "");
			if (!payload.ok) {
				const errMsg = typeof payload.error === "string" && payload.error ? payload.error : "Failed to launch stats dashboard";
				this.#rejectRpc(requestId, new Error(errMsg));
				return;
			}
			const url = typeof payload.url === "string" ? payload.url : "";
			const port = typeof payload.port === "number" && Number.isFinite(payload.port) ? payload.port : undefined;
			this.#resolveRpc(requestId, port !== undefined ? { url, port } : { url });
		}
	}

	/** `Agent.streamFn` forwarding LLM requests to native Swift `UnifiedLLMClient`. */
	createHostStreamFn(getProviderId: () => string | null): HostStreamFn {
		return (model: Model, context: Context, options?: SimpleStreamOptions) => {
			const streamId = makeCounterId("llm", ++this.#seq);
			const stream = createAssistantMessageEventStream();
			const partial: AssistantMessage = {
				role: "assistant",
				content: [],
				api: model.api,
				provider: model.provider,
				model: model.id,
				usage: emptyUsage(),
				stopReason: "stop",
				timestamp: Date.now(),
			};
			const pending: PendingStream = {
				stream,
				model,
				partial,
				textIndex: null,
				textBuffer: "",
				toolCalls: [],
				settled: false,
			};
			this.#streams.set(streamId, pending);
			stream.push({ type: "start", partial });

			if (options?.signal) {
				if (options.signal.aborted) {
					pending.settled = true;
					this.#streams.delete(streamId);
					partial.stopReason = "aborted";
					partial.errorMessage = "Aborted";
					stream.push({ type: "error", reason: "aborted", error: partial });
					return stream;
				}
				options.signal.addEventListener(
					"abort",
					() => {
						if (pending.settled) return;
						pending.settled = true;
						this.#streams.delete(streamId);
						this.post({ type: "llm.streamAbort", streamId });
						partial.stopReason = "aborted";
						partial.errorMessage = "Aborted";
						stream.push({ type: "error", reason: "aborted", error: partial });
					},
					{ once: true },
				);
			}

			const systemPrompt = Array.isArray(context.systemPrompt)
				? context.systemPrompt.join("\n\n")
				: (context.systemPrompt ?? "");

			this.post({
				type: "llm.streamStart",
				streamId,
				providerId: getProviderId() ?? "",
				modelId: model.id,
				systemPrompt,
				messages: serializeMessages(context.messages),
				tools: serializeTools(context.tools),
				...(typeof options?.maxTokens === "number" ? { maxTokens: options.maxTokens } : {}),
				...(typeof options?.temperature === "number" ? { temperature: options.temperature } : {}),
				...(typeof options?.reasoning === "string" ? { reasoning: options.reasoning } : {}),
			});

			return stream;
		};
	}

	/** Execute a workspace tool natively through Swift (`ACPPermissionPolicy` + `EntitlementGate`). */
	callHostTool(
		toolName: string,
		args: unknown,
		toolCallId: string,
		signal?: AbortSignal,
		worktreeRoot?: string,
	): Promise<ToolExecutionBridgeResult> {
		const requestId = makeCounterId("tool", ++this.#seq);
		return new Promise<ToolExecutionBridgeResult>((resolve, reject) => {
			if (signal?.aborted) {
				resolve({ ok: false, outputSummary: "Cancelled before execution.", isError: true });
				return;
			}
			const onAbort = () => {
				if (!this.#tools.has(requestId)) return;
				this.#tools.delete(requestId);
				resolve({ ok: false, outputSummary: "Cancelled.", isError: true });
			};
			signal?.addEventListener("abort", onAbort, { once: true });

			this.#tools.set(requestId, {
				resolve: res => {
					signal?.removeEventListener("abort", onAbort);
					resolve(res);
				},
				reject: err => {
					signal?.removeEventListener("abort", onAbort);
					reject(err);
				},
			});

			this.post({
				type: "tool.execute",
				requestId,
				toolCallId,
				toolName,
				argumentsJSON: JSON.stringify(args ?? {}),
				...(worktreeRoot !== undefined ? { worktreeRoot } : {}),
			});
		});
	}

	// ── MCP Bridge RPCs ─────────────────────────────────────────────────────

	mcpResolve(serverId: string, spec: McpResolveSpecPayload, signal?: AbortSignal): Promise<McpResolvedReply> {
		return this.#callRpc<McpResolvedReply>("mcp.resolve", "mcpr", { serverId, spec }, signal);
	}

	mcpAttach(serverId: string, tunnelId: string, signal?: AbortSignal): Promise<McpAttachedReply> {
		return this.#callRpc<McpAttachedReply>("mcp.attach", "mcpa", { serverId, tunnelId }, signal);
	}

	mcpSend(tunnelId: string, data: string): string {
		const requestId = makeCounterId("mcps", ++this.#seq);
		this.post({ type: "mcp.send", requestId, tunnelId, data });
		return requestId;
	}

	mcpDetach(tunnelId: string): string {
		const requestId = makeCounterId("mcpd", ++this.#seq);
		this.#mcpTunnels.delete(tunnelId);
		this.post({ type: "mcp.detach", requestId, tunnelId });
		return requestId;
	}

	onMcpTunnel(tunnelId: string, handlers: McpTunnelHandlers): () => void {
		this.#mcpTunnels.set(tunnelId, handlers);
		return () => {
			if (this.#mcpTunnels.get(tunnelId) === handlers) {
				this.#mcpTunnels.delete(tunnelId);
			}
		};
	}

	// ── VCS Bridge RPCs ─────────────────────────────────────────────────────

	vcsRefresh(worktreeRoot: string, signal?: AbortSignal): Promise<OmpVcsSnapshot | null> {
		return this.#callRpc<OmpVcsSnapshot | null>("vcs.refresh", "vcsr", { worktreeRoot }, signal);
	}

	vcsGitExec(worktreeRoot: string, argv: string[], signal?: AbortSignal): Promise<VcsGitResult> {
		return this.#callRpc<VcsGitResult>("vcs.gitExec", "vcsg", { worktreeRoot, argv }, signal);
	}

	onVcsSnapshot(listener: (snapshot: OmpVcsSnapshot | null) => void): () => void {
		this.#vcsSnapshotListeners.add(listener);
		return () => { this.#vcsSnapshotListeners.delete(listener); };
	}

	// ── Provider / Model Sync ───────────────────────────────────────────────

	emitModelChanged(providerId: string, modelId: string): void {
		this.post({ type: "model.changed", providerId, modelId });
	}

	onProvidersSync(listener: (payload: ProvidersSyncPayload) => void): () => void {
		this.#providersSyncListeners.add(listener);
		return () => { this.#providersSyncListeners.delete(listener); };
	}

	// ── Agents RPCs ─────────────────────────────────────────────────────────

	agentsList(params: Record<string, unknown> = {}, signal?: AbortSignal): Promise<AgentsResult> {
		return this.#callRpc<AgentsResult>("agents.list", "agl", params, signal);
	}

	agentsSpawn(params: Record<string, unknown>, signal?: AbortSignal): Promise<AgentsResult> {
		return this.#callRpc<AgentsResult>("agents.spawn", "ags", params, signal);
	}

	agentsSend(params: Record<string, unknown>, signal?: AbortSignal): Promise<AgentsResult> {
		return this.#callRpc<AgentsResult>("agents.send", "agm", params, signal);
	}

	agentsClose(params: Record<string, unknown>, signal?: AbortSignal): Promise<AgentsResult> {
		return this.#callRpc<AgentsResult>("agents.close", "agc", params, signal);
	}

	agentsSnapshot(params: Record<string, unknown> = {}, signal?: AbortSignal): Promise<AgentsResult> {
		return this.#callRpc<AgentsResult>("agents.snapshot", "agn", params, signal);
	}

	onAgentsChanged(listener: (snapshot: unknown) => void): () => void {
		this.#agentsChangedListeners.add(listener);
		return () => { this.#agentsChangedListeners.delete(listener); };
	}

	// ── OpenRouter Key Info RPC ─────────────────────────────────────────────

	fetchOpenRouterKeyInfo(): Promise<OpenRouterKeyInfoReply> {
		const requestId = makeCounterId("ork", ++this.#seq);
		return new Promise<OpenRouterKeyInfoReply>(resolve => {
			const timer = setTimeout(() => {
				if (!this.#pendingOpenRouterKeyInfo.has(requestId)) return;
				this.#pendingOpenRouterKeyInfo.delete(requestId);
				resolve({
					ok: false,
					status: 0,
					data: null,
					error: "timeout",
				});
			}, 10_000);
			if (typeof (timer as { unref?: () => void }).unref === "function") {
				(timer as { unref: () => void }).unref();
			}

			this.#pendingOpenRouterKeyInfo.set(requestId, {
				resolve: reply => {
					clearTimeout(timer);
					resolve(reply);
				},
				reject: () => {
					clearTimeout(timer);
					resolve({
						ok: false,
						status: 0,
						data: null,
						error: "unavailable",
					});
				},
			});

			this.post({
				type: "openrouter.keyInfo",
				requestId,
			});
		});
	}

	// ── Stats Dashboard RPC ─────────────────────────────────────────────────

	requestLaunchStatsDashboard(options?: { port?: number }): Promise<{ url: string; port?: number }> {
		const payload: Record<string, unknown> = {};
		if (options?.port !== undefined) payload.port = options.port;
		return this.#callRpc<{ url: string; port?: number }>("stats.launch", "stat", payload);
	}

	// ── Permissions & Lifecycle ─────────────────────────────────────────────

	resolvePermission(permissionId: string, decision: PermissionDecision): void {
		this.post({ type: "permission.resolve", permissionId, decision });
	}

	onStreamUsage(listener: (event: StreamUsageEvent) => void): () => void {
		this.#usageListeners.add(listener);
		return () => { this.#usageListeners.delete(listener); };
	}

	onRuntimeHydrate(listener: (payload: Record<string, unknown>) => void): () => void {
		this.#hydrateListeners.add(listener);
		return () => { this.#hydrateListeners.delete(listener); };
	}

	onOmpConfigSync(listener: (payload: OmpConfigSyncPayload) => void): () => void {
		this.#ompConfigSyncListeners.add(listener);
		return () => { this.#ompConfigSyncListeners.delete(listener); };
	}
}

let defaultHostBridge: HostBridge | null = null;
const defaultBridgeChangeListeners = new Set<(bridge: HostBridge) => void>();

export function getDefaultHostBridge(): HostBridge {
	if (!defaultHostBridge) {
		defaultHostBridge = new HostBridge();
	}
	return defaultHostBridge;
}

export function setDefaultHostBridge(bridge: HostBridge): void {
	defaultHostBridge = bridge;
	for (const listener of defaultBridgeChangeListeners) listener(bridge);
}

export function onDefaultHostBridgeChange(listener: (bridge: HostBridge) => void): () => void {
	defaultBridgeChangeListeners.add(listener);
	return () => { defaultBridgeChangeListeners.delete(listener); };
}

export function requestLaunchStatsDashboard(options?: { port?: number }): Promise<{ url: string; port?: number }> {
	return getDefaultHostBridge().requestLaunchStatsDashboard(options);
}
