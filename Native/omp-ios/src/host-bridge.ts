import { createAssistantMessageEventStream } from "@oh-my-pi/pi-ai/utils/event-stream";
import type { AssistantMessage, Context, Model, SimpleStreamOptions, ToolCall } from "@oh-my-pi/pi-ai";
import type { StreamFn } from "@oh-my-pi/pi-agent-core";

export type HostTransport = (message: Record<string, unknown>) => void;

export interface ToolExecutionBridgeResult {
	ok: boolean;
	outputSummary: string;
	diffPatch?: string;
	isError?: boolean;
	title?: string;
}

interface PendingStream {
	stream: ReturnType<typeof createAssistantMessageEventStream>;
	partial: AssistantMessage;
	textIndex: number | null;
	textBuffer: string;
	toolCalls: ToolCall[];
	settled: boolean;
}

interface PendingTool {
	resolve: (result: ToolExecutionBridgeResult) => void;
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

/**
 * Bidirectional structured bridge between the WKWebView `oh-my-pi` runtime and
 * native Swift (`UnifiedLLMClient` + Keychain + `ACPPermissionPolicy`).
 * Raw API keys NEVER cross this bridge into JavaScript.
 */
export class HostBridge {
	#send: HostTransport;
	#streams = new Map<string, PendingStream>();
	#tools = new Map<string, PendingTool>();
	#seq = 0;

	constructor(transport?: HostTransport) {
		this.#send = transport ?? ((payload) => {
			const handler = (globalThis as any).webkit?.messageHandlers?.vaOmp;
			if (handler && typeof handler.postMessage === "function") {
				handler.postMessage(payload);
			}
		});
	}

	post(message: Record<string, unknown>): void {
		this.#send(message);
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
		}
	}

	/** `Agent.streamFn` forwarding LLM requests to native Swift `UnifiedLLMClient`. */
	createHostStreamFn(getProviderId: () => string | null): StreamFn {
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
}
