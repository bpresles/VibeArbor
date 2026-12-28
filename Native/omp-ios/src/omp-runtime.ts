import { Agent } from "@oh-my-pi/pi-agent-core/agent";
import type { AgentEvent, AgentTool } from "@oh-my-pi/pi-agent-core/types";
import type { Model } from "@oh-my-pi/pi-ai";
import { diffWords, highlightCode, initWasm, isWasmLoaded, nativeAddonStatus, visibleWidth } from "@oh-my-pi/pi-natives/browser";
import { HostBridge, setDefaultHostBridge, type HostTransport } from "./host-bridge";
import { OmpTUISurface, type TUIEntry } from "./omp-tui-surface";

const OMP_VERSION = "19.8.15";
const DEFAULT_WASM_URL = "vibearbor-omp://local/pi_natives.wasm32-wasip1.wasm";

export interface RuntimeInitOptions {
	wasmInput?: ArrayBuffer | Uint8Array | string;
	transport?: HostTransport;
	dark?: boolean;
	columns?: number;
	rows?: number;
}

function makeModel(providerId: string, modelId: string): Model {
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
	} as Model;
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
];

function extractAssistantText(message: any): string {
	if (!message || !Array.isArray(message.content)) return "";
	return message.content
		.filter((b: any) => b?.type === "text" && typeof b.text === "string")
		.map((b: any) => b.text)
		.join("");
}

export class OmpAgentRuntime {
	readonly bridge: HostBridge;
	agent: Agent | null = null;
	readonly tui: OmpTUISurface;
	#providerId: string | null = null;
	#modelId = "unconfigured";
	#worktreeRoot = "/workspace";
	#wasmLoaded = false;
	#wasmVersion: string | null = null;
	#wasmError: string | null = null;
	#activeAssistantEntryId: string | null = null;
	#pendingTurnReply: { onText: (text: string) => void; onError: (error: string) => void } | null = null;
	#seq = 0;

	constructor(options: RuntimeInitOptions = {}) {
		this.bridge = new HostBridge(options.transport);

		this.tui = new OmpTUISurface(
			{
				onSubmit: (text) => {
					this.bridge.post({ type: "tui.prompt", text });
					void this.sendPrompt({ prompt: text, providerId: this.#providerId ?? "", modelId: this.#modelId, worktreeRoot: this.#worktreeRoot });
				},
				onCancel: () => this.cancel(),
				onClear: () => this.clear(),
				onExit: () => {
					void this.stopTUI();
					this.bridge.post({ type: "tui.exit" });
				},
				onPermissionReply: (decision) => {
					this.tui.permissionText.set(null);
					this.tui.renderNow();
					this.bridge.post({ type: "tui.permission", decision });
				},
				onOutput: (ansi) => this.bridge.post({ type: "tui.output", data: ansi }),
				onTitle: (title) => this.bridge.post({ type: "tui.title", title }),
			},
			options.dark ?? true,
			options.columns ?? 100,
			options.rows ?? 30,
		);
	}

	#ensureAgent(): Agent {
		if (this.agent) return this.agent;
		const tools: AgentTool<any>[] = TOOL_SPECS.map(spec => ({
			name: spec.name,
			label: spec.label,
			description: spec.description,
			parameters: spec.parameters as any,
			execute: async (toolCallId: string, params: unknown, signal?: AbortSignal) => {
				const res = await this.bridge.callHostTool(spec.name, params, toolCallId, signal, this.#worktreeRoot);
				const summary = res.diffPatch ? `${res.outputSummary}\n\n${res.diffPatch}` : res.outputSummary;
				return {
					content: [{ type: "text" as const, text: summary || (res.ok ? "ok" : "error") }],
					details: { diffPatch: res.diffPatch, title: res.title ?? spec.name, ok: res.ok },
				};
			},
		}));
		const agent = new Agent({
			streamFn: this.bridge.createHostStreamFn(() => this.#providerId),
			initialState: {
				model: makeModel("byok", this.#modelId),
				tools,
			},
		});
		agent.subscribe((event: AgentEvent) => {
			try {
				this.#onAgentEvent(event);
			} catch (err) {
				const msg = err instanceof Error ? err.message : String(err);
				this.#pendingTurnReply?.onError(msg);
				this.bridge.post({ type: "runtime.error", kind: "agentEvent", message: msg });
			}
		});
		this.agent = agent;
		return agent;
	}

	async init(wasmInput?: ArrayBuffer | Uint8Array | string): Promise<Record<string, unknown>> {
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
			this.#ensureAgent();
		} catch (err) {
			this.#wasmError = this.#wasmError ?? (err instanceof Error ? err.message : String(err));
		}

		const status = this.status();
		this.bridge.post({ type: "runtime.ready", ...status });
		return status;
	}

	status() {
		return {
			ompVersion: OMP_VERSION,
			wasmLoaded: this.#wasmLoaded,
			wasmVersion: this.#wasmVersion ?? OMP_VERSION,
			wasmError: this.#wasmError,
			tuiRunning: this.tui.isRunning,
			modelId: this.#modelId,
			worktreeRoot: this.#worktreeRoot,
			status: this.tui.status(),
		};
	}

	async sendPrompt(args: {
		prompt: string;
		providerId?: string;
		modelId?: string;
		worktreeRoot?: string;
		systemPrompt?: string;
	}): Promise<{ text: string; error: string | null }> {
		const agent = this.#ensureAgent();
		if (args.providerId) this.#providerId = args.providerId;
		if (args.modelId) this.#modelId = args.modelId;
		if (args.worktreeRoot) this.#worktreeRoot = args.worktreeRoot;
		this.tui.setMetadata(this.#modelId, this.#worktreeRoot);
		agent.setModel(makeModel(this.#providerId ?? "byok", this.#modelId));
		if (args.systemPrompt !== undefined) {
			agent.setSystemPrompt(args.systemPrompt);
		}

		const text = (args.prompt ?? "").trim();
		if (!text) return { text: "", error: null };

		if (agent.state.isStreaming) {
			await this.steer(text);
			return { text: "", error: null };
		}

		this.tui.entries.set([
			...this.tui.entries(),
			{ id: `u-${++this.#seq}`, kind: "user", text },
		]);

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
			await agent.prompt(text);
			if (!turnError && agent.state.error) {
				turnError = agent.state.error;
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
		this.#ensureAgent().steer({
			role: "user",
			content: [{ type: "text", text: trimmed }],
			timestamp: Date.now(),
		});
		this.bridge.post({ type: "agent.event", eventType: "queued_steer", text: trimmed });
	}

	cancel(): void {
		this.agent?.abort();
		this.tui.permissionText.set(null);
		this.tui.status.set("cancelled");
		this.bridge.post({ type: "agent.event", eventType: "cancelled" });
	}

	clear(): void {
		this.agent?.abort();
		this.agent?.clearMessages();
		this.#activeAssistantEntryId = null;
		this.tui.permissionText.set(null);
		this.tui.entries.set([]);
		this.tui.status.set("idle");
		this.bridge.post({ type: "agent.event", eventType: "cleared" });
	}

	async startTUI(args: { columns?: number; rows?: number; dark?: boolean; modelId?: string; worktreeRoot?: string; files?: string[] } = {}): Promise<void> {
		if (args.modelId) this.#modelId = args.modelId;
		if (args.worktreeRoot) this.#worktreeRoot = args.worktreeRoot;
		if (Array.isArray(args.files)) this.tui.setWorkspaceFiles(args.files);
		this.tui.setMetadata(this.#modelId, this.#worktreeRoot);
		this.bridge.post({ type: "workspace.listFiles", worktreeRoot: this.#worktreeRoot });
		await this.tui.start(args.columns, args.rows, args.dark);
	}

	setWorkspaceFiles(files: string[]): void {
		if (Array.isArray(files)) this.tui.setWorkspaceFiles(files);
	}

	async stopTUI(): Promise<void> {
		await this.tui.stop();
	}

	sendTUIInput(data: string): void {
		this.tui.feedRawInput(data);
	}

	resizeTUI(columns: number, rows: number): void {
		this.tui.resize(columns, rows);
	}

	setTheme(dark: boolean): void {
		this.tui.setDark(dark);
	}

	setPermissionState(text: string | null): void {
		this.tui.permissionText.set(text);
		this.tui.status.set(text ? "waitingPermission" : this.agent?.state.isStreaming ? "running" : "idle");
		this.tui.renderNow();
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

		// Render one real TUI frame into an isolated capture buffer.
		let capturedANSI = "";
		const probe = new OmpTUISurface(
			{
				onSubmit: () => {},
				onCancel: () => {},
				onClear: () => {},
				onExit: () => {},
				onPermissionReply: () => {},
				onOutput: chunk => { capturedANSI += chunk; },
			},
			true,
			80,
			24,
		);
		await probe.start(80, 24, true);
		await Promise.resolve();
		await probe.stop();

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
			tuiContainsBrand: capturedANSI.includes("oh-my-pi"),
		};
	}

	#onAgentEvent(event: AgentEvent): void {
		switch (event.type) {
			case "agent_start":
				this.tui.status.set("running");
				this.bridge.post({ type: "agent.event", eventType: "agent_start" });
				break;
			case "message_start":
				if (event.message.role === "assistant") {
					const id = `a-${++this.#seq}`;
					this.#activeAssistantEntryId = id;
					this.tui.entries.set([
						...this.tui.entries(),
						{ id, kind: "assistant", text: "", streaming: true },
					]);
					this.bridge.post({ type: "agent.event", eventType: "assistant_start", id });
				}
				break;
			case "message_update":
				if (event.assistantMessageEvent.type === "text_delta" && this.#activeAssistantEntryId) {
					const text = extractAssistantText(event.message);
					if (text) this.#pendingTurnReply?.onText(text);
					const id = this.#activeAssistantEntryId;
					this.tui.entries.set(
						this.tui.entries().map((entry): TUIEntry =>
							entry.id === id && entry.kind === "assistant"
								? { ...entry, text, streaming: true }
								: entry,
						),
					);
					this.bridge.post({
						type: "agent.event",
						eventType: "text_delta",
						id,
						delta: event.assistantMessageEvent.delta,
						text,
					});
				}
				break;
			case "message_end":
				if (event.message.role === "assistant") {
					const text = extractAssistantText(event.message);
					const errMsg = (event.message as any).errorMessage;
					if (text) this.#pendingTurnReply?.onText(text);
					if (errMsg) this.#pendingTurnReply?.onError(String(errMsg));
					if (this.#activeAssistantEntryId) {
						const id = this.#activeAssistantEntryId;
						this.tui.entries.set(
							this.tui.entries().map((entry): TUIEntry =>
								entry.id === id && entry.kind === "assistant"
									? { ...entry, text: text || (errMsg ? `Error: ${errMsg}` : ""), streaming: false }
									: entry,
							),
						);
						this.bridge.post({
							type: "agent.event",
							eventType: "assistant_end",
							id,
							text,
							stopReason: (event.message as any).stopReason ?? "stop",
							errorMessage: errMsg ?? null,
						});
						this.#activeAssistantEntryId = null;
					}
				}
				break;
			case "tool_execution_start": {
				const id = `t-${event.toolCallId}`;
				this.tui.entries.set([
					...this.tui.entries(),
					{ id, kind: "tool", name: event.toolName, status: "running", summary: JSON.stringify(event.args ?? {}).slice(0, 120) },
				]);
				this.bridge.post({
					type: "agent.event",
					eventType: "tool_start",
					toolCallId: event.toolCallId,
					toolName: event.toolName,
					argsJSON: JSON.stringify(event.args ?? {}),
				});
				break;
			}
			case "tool_execution_end": {
				const id = `t-${event.toolCallId}`;
				const summary = event.result?.content?.[0]?.text ?? "";
				const diffPatch = event.result?.details?.diffPatch;
				const isError = Boolean(event.isError || event.result?.details?.ok === false);
				this.tui.entries.set(
					this.tui.entries().map((entry): TUIEntry =>
						entry.id === id && entry.kind === "tool"
							? { ...entry, status: isError ? "error" : "done", summary, diff: diffPatch }
							: entry,
					),
				);
				this.bridge.post({
					type: "agent.event",
					eventType: "tool_end",
					toolCallId: event.toolCallId,
					toolName: event.toolName,
					summary,
					diffPatch: diffPatch ?? null,
					isError,
				});
				break;
			}
			case "agent_end":
				this.tui.status.set("idle");
				this.bridge.post({ type: "agent.event", eventType: "agent_end" });
				break;
		}
	}
}

function attachGlobalRuntime(): void {
	const g = globalThis as any;
	if (typeof g.window === "undefined") return;
	const runtime = new OmpAgentRuntime();
	setDefaultHostBridge(runtime.bridge);
	g.__vaOmpReceive = (payload: Record<string, unknown>) => runtime.bridge.receive(payload);
	g.__vaOmp = {
		status: () => runtime.status(),
		sendPrompt: (args: any) => runtime.sendPrompt(args),
		steer: (text: string) => runtime.steer(text),
		cancel: () => runtime.cancel(),
		clear: () => runtime.clear(),
		startTUI: (args: any) => runtime.startTUI(args),
		stopTUI: () => runtime.stopTUI(),
		sendTUIInput: (data: string) => runtime.sendTUIInput(data),
		resizeTUI: (cols: number, rows: number) => runtime.resizeTUI(cols, rows),
		setTheme: (dark: boolean) => runtime.setTheme(dark),
		setWorkspaceFiles: (files: string[]) => runtime.setWorkspaceFiles(files),
		setPermissionState: (text: string | null) => runtime.setPermissionState(text),
		smokeCheck: () => runtime.smokeCheck(),
	};
	void runtime.init();
}

attachGlobalRuntime();
