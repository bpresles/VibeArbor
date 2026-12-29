// Focused barrel shim for `@oh-my-pi/pi-ai` inside `omp-ios`.
// Keeps ONLY the pure-JS helpers required by `@oh-my-pi/pi-agent-core`,
// dropping all desktop HTTP/SDK provider transports (all LLM traffic goes
// strictly through Swift `UnifiedLLMClient` over the `vaOmp` bridge).
export {
	isApiKeyResolver,
	resolveApiKeyOnce,
	seedApiKeyResolver,
	withRequestServiceTier,
} from "../../vendor/oh-my-pi/packages/ai/src/auth-retry.ts";
export {
	AssistantMessageEventStream,
	EventStream,
	createAssistantMessageEventStream,
} from "../../vendor/oh-my-pi/packages/ai/src/utils/event-stream.ts";
export {
	stripSchemaDescriptions,
	toolWireSchema,
} from "../../vendor/oh-my-pi/packages/ai/src/utils/schema/wire.ts";
export { validateToolArguments } from "../../vendor/oh-my-pi/packages/ai/src/utils/validation.ts";

export {
	DIRECT_STREAM_DISABLED_MSG,
	complete,
	completeSimple,
	getHostDefaultStreamFn,
	setHostDefaultStreamFn,
	stream,
	streamSimple,
	type HostDefaultStreamFn,
} from "./stubs/pi-ai-stream-stub.ts";

export async function retryTransientCompletion<T>(fn: () => Promise<T>): Promise<T> {
	return fn();
}

export function shouldSendServiceTier(): boolean {
	return false;
}
