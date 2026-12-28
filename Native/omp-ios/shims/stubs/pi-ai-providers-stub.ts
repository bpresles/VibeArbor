/**
 * Consolidated no-op / graceful-error stub for desktop HTTP provider modules in `packages/ai/src/providers/**`.
 * Pure-TS helpers (`transform-messages`, `vision-guard`, `anthropic-state`, `anthropic-identity`,
 * `anthropic-slow-mode`, `openai-responses-state`, `openai-wire-prefix`, `openai-data-uri`,
 * `claude-code-fingerprint`) stay real and are NOT routed here.
 */

function disabledProviderError(provider: string): Error {
	return new Error(`Desktop provider "${provider}" is disabled on iPadOS; use HostBridge streamFn.`);
}

// ── register-builtins / generic stream stubs ──
export function setBedrockProviderModule(): void {}
export function setCursorProviderModule(): void {}
export function streamAnthropic(): never { throw disabledProviderError("anthropic"); }
export function streamAntigravityCli(): never { throw disabledProviderError("antigravity-cli"); }
export function streamAppleFoundationModels(): never { throw disabledProviderError("apple-foundation-models"); }
export function streamAzureOpenAIResponses(): never { throw disabledProviderError("azure-openai-responses"); }
export function streamBedrock(): never { throw disabledProviderError("amazon-bedrock"); }
export function streamCursor(): never { throw disabledProviderError("cursor"); }
export function streamDevin(): never { throw disabledProviderError("devin"); }
export function streamGitLabDuo(): never { throw disabledProviderError("gitlab-duo"); }
export function streamGitLabDuoWorkflow(): never { throw disabledProviderError("gitlab-duo-workflow"); }
export function streamGoogle(): never { throw disabledProviderError("google"); }
export function streamGoogleInteractions(): never { throw disabledProviderError("google-interactions"); }
export function streamGoogleVertex(): never { throw disabledProviderError("google-vertex"); }
export function streamKimi(): never { throw disabledProviderError("kimi"); }
export function streamKiro(): never { throw disabledProviderError("kiro"); }
export function streamMock(): never { throw disabledProviderError("mock"); }
export function streamOllama(): never { throw disabledProviderError("ollama"); }
export function streamOpenAICodexResponses(): never { throw disabledProviderError("openai-codex-responses"); }
export function streamOpenAICompletions(): never { throw disabledProviderError("openai-completions"); }
export function streamOpenAIResponses(): never { throw disabledProviderError("openai-responses"); }
export function streamPiNative(): never { throw disabledProviderError("pi-native"); }
export function streamSynthetic(): never { throw disabledProviderError("synthetic"); }

// ── anthropic-* ──
export function claudeCacheKeepaliveHeldUntil(): number | undefined { return undefined; }
export function noteClaudeCacheActivity(): void {}
export function declaresAnthropicCompactionEndpoint(): boolean { return false; }
export function supportsAnthropicCompaction(): boolean { return false; }
export function supportsBedrockConverseCompaction(): boolean { return false; }
export function resolveAnthropicCompactionEffort(): undefined { return undefined; }
export function anthropicHostRunsTool(): boolean { return false; }
export const THINKING_BINDING_CONTROLS_BETA = "thinking-binding-controls-2026-08-01";
export const THINKING_DISPLAY_UPDATES_BETA = "thinking-display-updates-2026-08-18";
export const THINKING_DISPLAY_TITLES_BETA = "thinking-display-titles-2026-12-01";
export function isAnthropicServerToolHistoryBlock(): boolean { return false; }
export function mergeHeaders(
	...sources: Array<Record<string, string | undefined> | undefined>
): Record<string, string> {
	const out: Record<string, string> = {};
	for (const src of sources) {
		if (!src) continue;
		for (const [k, v] of Object.entries(src)) {
			if (v !== undefined) out[k] = v;
		}
	}
	return out;
}
export function buildBetaHeader(baseBetas: readonly string[] = [], extraBetas: readonly string[] = []): string {
	return [...new Set([...baseBetas, ...extraBetas])].join(",");
}
export function buildAnthropicHeaders(): Record<string, string> { return {}; }
export function resolveAnthropicCustomHeadersForBaseUrl(): Record<string, string> { return {}; }

// ── antigravity-cli ──
export function antigravityCliReplayedDigests(): Set<string> { return new Set(); }
export function configureAgyConversationSweep(): void {}
export function transcriptDigest(): string { return ""; }

// ── apple-foundation-models ──
export function getAppleFoundationModelsAvailability(): { available: false; reason: string } {
	return { available: false, reason: "Apple Foundation Models bridge disabled in JS runtime" };
}

// ── aws-sigv4 ──
export async function signRequest(): Promise<never> {
	throw disabledProviderError("aws-sigv4");
}

// ── connection-prewarm / cowork-fetch / pi-native-client ──
export function prewarmModelConnection(): void {}
export async function coworkFetch(): Promise<never> { throw disabledProviderError("cowork-fetch"); }
export function piNativeTunnelUrl(): string | undefined { return undefined; }

// ── cursor-pi-args ──
export function cursorRawReadPath(p: string): string { return p; }
export function omitUndefinedArgs<T extends Record<string, unknown>>(obj: T): Partial<T> { return obj; }
export function piEscapeRegexLiteral(s: string): string { return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"); }
export function piGrepSkip(): string | undefined { return undefined; }
export function piJoinPath(...parts: string[]): string { return parts.join("/"); }
export function piLimit(n?: number): number | undefined { return n; }
export function piLsPath(p: string): string { return p; }
export function piReadPath(p: string): string { return p; }
export function piReadPathHasRange(): boolean { return false; }
export function piTimeout(ms?: number): number | undefined { return ms; }
export function shellDeadlineSeconds(ms?: number): number | undefined {
	return typeof ms === "number" ? Math.ceil(ms / 1000) : undefined;
}

// ── delta-tunnel-* ──
export const TUNNEL_TURN_HEADERS = {} as const;
export function tunnelZstdSupported(): boolean { return false; }
export class DeltaTunnelSessions {
	dispose(): void {}
}

// ── grammar ──
export function customToolInput(): unknown { return {}; }

// ── inference-headers ──
export function applyInferenceHeaders(headers: Record<string, string> = {}): Record<string, string> { return headers; }
export function applySessionHeader(headers: Record<string, string> = {}): Record<string, string> { return headers; }
export function resolveOpenCodeGoCacheAffinity(): undefined { return undefined; }
export function withInferenceUserAgent(headers: Record<string, string> = {}): Record<string, string> { return headers; }

// ── ollama / openai-* / responses-* ──
export function ollamaChatDropsOwnThinking(): boolean { return false; }
export function getCodexAttestationHeader(): string | undefined { return undefined; }
export function setCodexAttestationProvider(): void {}
export function createOpenAICodexCompactionRequestContext(): Record<string, unknown> { return {}; }
export function openCodexCompactionEventStream(): never { throw disabledProviderError("openai-codex-responses"); }
export function getOpenAICodexTransportDetails(): undefined { return undefined; }
export function resetOpenAICodexHistoryAfterCompaction(): void {}
export function recordOpenAICodexCompactionResult(): void {}
export function isOpenAICodexWebSocketPreferred(): boolean { return false; }
export function configureCodexAccessPrograms(): void {}
export function applyCodexResponsesLiteShape<T>(payload: T): T { return payload; }
export function moveCodexInstructionsToInput<T>(payload: T): T { return payload; }
export function resolveCodexResponsesLite(): boolean { return false; }
export function withCodexRoutingFieldsFirst<T>(payload: T): T { return payload; }
export function completionsDropsOwnThinking(): boolean { return false; }
export function dropToolCallReasoningDetail<T>(msg: T): T { return msg; }
export function getReasoningOpaqueReplay(): undefined { return undefined; }
export function isLiteLLMThinkingSignature(): boolean { return false; }
export function getOpenAIResponsesLivePrefix(): undefined { return undefined; }
export function openOpenAIResponsesCompactionEventStream(): never { throw disabledProviderError("openai-responses"); }
export function sharesPromptCacheHead(): boolean { return false; }
export function calculateOpenAIUsageAccounting() {
	return { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0 };
}
export function convertResponsesInputAudio(): null { return null; }
export function convertResponsesInputVideoReference(): null { return null; }
export function encodeResponsesToolResultOutput(v: unknown): string { return typeof v === "string" ? v : JSON.stringify(v ?? ""); }
export function getNativeResponsesHistoryItems(): unknown[] { return []; }
export function getOpenAIPromptCacheKey(): string | undefined { return undefined; }
export function normalizeOpenAIPromptCacheKey(k?: string): string | undefined { return k; }
export function getOpenAIResponsesRoutingSessionId(): string | undefined { return undefined; }
export function getReplayableNativeResponsesHistoryItems(): unknown[] { return []; }
export function hoistInterleavedResponsesToolBatchMessages<T>(msgs: T): T { return msgs; }
export function modelSupportsVideoRead(): boolean { return false; }
export function parseAzureDeploymentNameMap(): Map<string, string> { return new Map(); }
export function parseTextSignature(): undefined { return undefined; }
export function replaysNativeResponsesHistory(): boolean { return false; }
export function replaysNativeResponsesTurn(): boolean { return false; }
export function resolveOpenAIRequestSetup(): Record<string, unknown> { return {}; }
export function mapOpenAIReasoningEffort(e?: string): string | undefined { return e; }
export class ResponsesWebSocketTransportError extends Error {}

// ── xai-base-url ──
export const XAI_DEFAULT_BASE_URL = "https://api.x.ai/v1";
export function resolveXaiBaseUrl(_provider: string, baseUrl?: string): string | undefined {
	return baseUrl ?? XAI_DEFAULT_BASE_URL;
}
