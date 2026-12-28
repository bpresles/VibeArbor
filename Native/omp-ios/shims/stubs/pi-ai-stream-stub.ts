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

const DIRECT_STREAM_DISABLED_MSG =
	"Direct provider streaming is disabled on iPadOS; configure HostBridge streamFn.";

function makeDisabledErrorMessage(model?: Partial<Model<Api>>): AssistantMessage {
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
		stopReason: "error",
		errorMessage: DIRECT_STREAM_DISABLED_MSG,
		timestamp: Date.now(),
	};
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

export function stream<TApi extends Api>(
	model: Model<TApi>,
	_context: Context,
	_options?: OptionsForApi<TApi>,
): AssistantMessageEventStream {
	const s = new AssistantMessageEventStream();
	const error = makeDisabledErrorMessage(model);
	queueMicrotask(() => {
		s.push({ type: "error", reason: "error", error });
		s.end(error);
	});
	return s;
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
	return stream(model, context, options as OptionsForApi<TApi>);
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
