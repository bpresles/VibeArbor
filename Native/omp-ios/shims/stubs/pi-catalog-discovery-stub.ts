/**
 * Lean stub for desktop proprietary discovery & wire/provider-model modules (`discovery/cursor`, `discovery/devin`, `wire/cursor`, `amazon-bedrock`).
 */
export async function fetchCursorUsableModels(): Promise<unknown[]> { return []; }
export async function fetchDevinModels(): Promise<unknown[]> { return []; }
export async function fetchGitLabDuoWorkflowModels(): Promise<unknown[]> { return []; }
export function buildGitLabDuoWorkflowFallbackModel(): undefined { return undefined; }

export const CURSOR_DEFAULT_BASE_URL = "";
export const CURSOR_CLIENT_VERSION = "";
export const CURSOR_RUN_PATH = "";
export const CURSOR_RUN_SSE_PATH = "";
export const CURSOR_BIDI_APPEND_PATH = "";
export const CURSOR_GET_USABLE_MODELS_PATH = "";
export const CURSOR_GET_DEFAULT_MODEL_PATH = "";
export const CURSOR_AVAILABLE_MODELS_PATH = "";
export function cursorClientHeaders(): Record<string, string> { return {}; }

export function bedrockRuntimeReference(): undefined { return undefined; }
export function amazonBedrockModelManagerOptions() {
	return { providerId: "amazon-bedrock", staticModels: [] as unknown[] };
}

export function mapStencilModel(): null { return null; }
export function stencilModelManagerOptions() {
	return { providerId: "stencil", staticModels: [] as unknown[] };
}
