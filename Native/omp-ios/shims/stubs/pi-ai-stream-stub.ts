/**
 * Lean `packages/ai/src/stream.ts` stub for OmpRuntime-M7.
 * All LLM streaming on iPadOS is routed through HostBridge `streamFn` -> Swift `UnifiedLLMClient`.
 * Direct calls to `stream()` / `streamSimple()` / `complete()` / `completeSimple()` return a clean error.
 */
import type { Effort, StandardEffort } from "@oh-my-pi/pi-catalog/effort";
import type {
	Api,
	AssistantMessage,
	Context,
	Model,
	OptionsForApi,
	SimpleStreamOptions,
	ToolChoice,
} from "../../../vendor/oh-my-pi/packages/ai/src/types";
import { AssistantMessageEventStream } from "../../../vendor/oh-my-pi/packages/ai/src/utils/event-stream";

export const DIRECT_STREAM_DISABLED_MSG =
	"Direct provider streaming is disabled on iPadOS; configure HostBridge streamFn.";

export type HostDefaultStreamFn = (
	model: Model<Api>,
	context: Context,
	options?: SimpleStreamOptions,
) => AssistantMessageEventStream;

let defaultHostStreamFn: HostDefaultStreamFn | undefined;
let inSyncHostStreamDispatch = false;

export function setHostDefaultStreamFn(fn: HostDefaultStreamFn | undefined): void {
	defaultHostStreamFn = fn;
}

export function getHostDefaultStreamFn(): HostDefaultStreamFn | undefined {
	return defaultHostStreamFn;
}

function makeStreamErrorMessage(
	model?: Partial<Model<Api>>,
	message: string = DIRECT_STREAM_DISABLED_MSG,
	stopReason: "error" | "aborted" = "error",
): AssistantMessage {
	return {
		role: "assistant",
		content: [],
		api: (model?.api ?? "openai-completions") as Api,
		provider: model?.provider ?? "unknown",
		model: model?.id ?? "unknown",
		usage: {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		},
		stopReason,
		errorMessage: message,
		timestamp: Date.now(),
	};
}

function emitStreamError(model: Partial<Model<Api>> | undefined, message: string): AssistantMessageEventStream {
	const s = new AssistantMessageEventStream();
	const error = makeStreamErrorMessage(model, message);
	queueMicrotask(() => {
		s.push({ type: "error", reason: "error", error });
		s.end(error);
	});
	return s;
}

export interface ProviderSlotAcquireOptions {
	provider?: string;
	signal?: AbortSignal;
}

export interface ProviderSlotBroker {
	acquire?(options: ProviderSlotAcquireOptions): Promise<() => void>;
}

let slotBroker: ProviderSlotBroker | undefined;

export function configureProviderMaxInFlightRequests(_limits: Record<string, number> | undefined): void {}
export function configureProviderSlotBroker(broker: ProviderSlotBroker | undefined): void {
	slotBroker = broker;
}
export function hasProviderSlotBroker(): boolean {
	return slotBroker !== undefined;
}
export function providerHasInFlightLimit(_provider: string, _limits: Record<string, number>): boolean {
	return false;
}
export const __providerInFlightForTesting = {
	reset() {},
	activeCount() { return 0; },
};

function dispatchHostStream<TApi extends Api>(
	model: Model<TApi>,
	context: Context,
	options?: SimpleStreamOptions,
): AssistantMessageEventStream {
	const hostFn = defaultHostStreamFn;
	if (!hostFn) {
		return emitStreamError(model, DIRECT_STREAM_DISABLED_MSG);
	}
	if (inSyncHostStreamDispatch) {
		return emitStreamError(model, "Re-entrant HostBridge streamFn invocation aborted.");
	}
	try {
		inSyncHostStreamDispatch = true;
		const result = hostFn(model as Model<Api>, context, options) as unknown;
		if (result && typeof (result as Promise<AssistantMessageEventStream>).then === "function") {
			const proxy = new AssistantMessageEventStream();
			const signal = options?.signal;
			let settled = false;

			const emitAbort = () => {
				if (settled || proxy.done) return;
				settled = true;
				const reason = signal?.reason;
				const msg =
					reason instanceof Error
						? reason.message
						: typeof reason === "string" && reason.length > 0
							? reason
							: "Stream aborted";
				const error = makeStreamErrorMessage(model, msg, "aborted");
				proxy.push({ type: "error", reason: "aborted", error });
				proxy.end(error);
			};

			if (signal?.aborted) {
				emitAbort();
			} else if (signal) {
				signal.addEventListener("abort", emitAbort, { once: true });
			}

			Promise.resolve(result as Promise<AssistantMessageEventStream>)
				.then(async inner => {
					if (settled || proxy.done) return;
					settled = true;
					signal?.removeEventListener("abort", emitAbort);
					for await (const ev of inner) {
						if (proxy.done) break;
						proxy.push(ev);
					}
					if (!proxy.done) {
						proxy.end(await inner.result());
					}
				})
				.catch(err => {
					if (settled || proxy.done) return;
					settled = true;
					signal?.removeEventListener("abort", emitAbort);
					const msg = err instanceof Error ? err.message : String(err);
					const error = makeStreamErrorMessage(model, msg);
					proxy.push({ type: "error", reason: "error", error });
					proxy.end(error);
				});
			return proxy;
		}
		if (result && typeof (result as AssistantMessageEventStream).result === "function") {
			return result as AssistantMessageEventStream;
		}
		return emitStreamError(model, "HostBridge streamFn returned an invalid stream.");
	} catch (err) {
		const msg = err instanceof Error ? err.message : String(err);
		return emitStreamError(model, msg);
	} finally {
		inSyncHostStreamDispatch = false;
	}
}

export function stream<TApi extends Api>(
	model: Model<TApi>,
	context: Context,
	options?: OptionsForApi<TApi>,
): AssistantMessageEventStream {
	return dispatchHostStream(model, context, options as SimpleStreamOptions | undefined);
}

export async function complete<TApi extends Api>(
	model: Model<TApi>,
	context: Context,
	options?: OptionsForApi<TApi>,
): Promise<AssistantMessage> {
	return stream(model, context, options).result();
}

export function streamSimple<TApi extends Api>(
	model: Model<TApi>,
	context: Context,
	options?: SimpleStreamOptions,
): AssistantMessageEventStream {
	return dispatchHostStream(model, context, options);
}

export async function completeSimple<TApi extends Api>(
	model: Model<TApi>,
	context: Context,
	options?: SimpleStreamOptions,
): Promise<AssistantMessage> {
	return streamSimple(model, context, options).result();
}

export const OUTPUT_FALLBACK_BUFFER = 4000;
export const ANTHROPIC_THINKING: Record<StandardEffort, number> = {
	minimal: 1024,
	low: 2048,
	medium: 8192,
	high: 16384,
};

export function mapAnthropicToolChoice(choice?: ToolChoice): unknown {
	if (!choice) return undefined;
	if (typeof choice === "string") return { type: choice };
	return choice;
}

export function mapGoogleToolChoice(choice?: ToolChoice): unknown {
	return choice;
}

export function standardEffort(effort: Effort): StandardEffort;
export function standardEffort(effort: Effort | undefined): StandardEffort | undefined;
export function standardEffort(effort: Effort | undefined): StandardEffort | undefined {
	if (effort === undefined) return undefined;
	if (effort === "xhigh") return "high";
	return effort;
}
