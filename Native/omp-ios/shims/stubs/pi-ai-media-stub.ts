/**
 * Lean stub for `packages/ai/src/{embeddings,images,judgment,rerank,speech,transcription,video}/**` in OmpRuntime-M7.
 */
export const PROVIDER_IMAGE_OMISSION_TEXT = "[image omitted]";
export function formatProviderImageOmission(note?: string): string {
	return note ? `[image omitted: ${note}]` : PROVIDER_IMAGE_OMISSION_TEXT;
}
export function parseProviderImageOmission(): null { return null; }
export function isImageGenerationApi(): boolean { return false; }
export async function generateImage(): Promise<never> {
	throw new Error("Image generation is disabled in JS runtime on iPadOS.");
}

export function isJudgmentApi(): boolean { return false; }
export function judgeQuestions<T>(file: T): T { return file; }
export function renderQuestion<Q>(question: Q): Q { return question; }
export function tokenUsage(input: number | undefined, output: number | undefined, cost = 0) {
	const inputTokens = typeof input === "number" && Number.isFinite(input) ? input : 0;
	const outputTokens = typeof output === "number" && Number.isFinite(output) ? output : 0;
	const billedCost = Number.isFinite(cost) ? cost : 0;
	return {
		input: inputTokens,
		output: outputTokens,
		cacheRead: 0,
		cacheWrite: 0,
		totalTokens: inputTokens + outputTokens,
		cost: { input: billedCost, output: 0, cacheRead: 0, cacheWrite: 0, total: billedCost },
	};
}

export const DEFAULT_XAI_VOICE_ID = "";
export function isSpeechApi(): boolean { return false; }
export function speechModelSupportsFormat(): boolean { return false; }
export async function synthesizeSpeech(): Promise<never> {
	throw new Error("TTS synthesis is disabled in JS runtime on iPadOS.");
}
