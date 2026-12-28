/**
 * Lean `packages/catalog/src/provider-models/openai-compat.ts` stub for OmpRuntime-M7.
 * Drops 266 KiB of desktop OpenAI-compatible provider rosters while keeping curated static slices
 * and OpenAI-compat discovery/pricing helpers working.
 */
import { getBundledModelSlice } from "../../../vendor/oh-my-pi/packages/catalog/src/models";
import type { Api, TokenCost } from "../../../vendor/oh-my-pi/packages/catalog/src/types";

export const OPENROUTER_BASE_URL = "https://openrouter.ai/api/v1";
export const OPENAI_COMPAT_DISCOVERY_DEFAULT_CONTEXT_WINDOW = 128_000;
export const OPENAI_COMPAT_DISCOVERY_DEFAULT_MAX_TOKENS = 8_192;
export const MODELS_DEV_PROVIDER_DESCRIPTORS: readonly unknown[] = [];
export const MODELS_DEV_CATALOG_PROVIDER_IDS: readonly string[] = Object.freeze([
	"anthropic",
	"openai",
	"google",
	"mistral",
	"openrouter",
]);

export function openrouterDecisionsBaseUrl(chatBaseUrl: string): string {
	const trimmed = chatBaseUrl.replace(/\/+$/g, "");
	const withoutV1 = trimmed.endsWith("/v1") ? trimmed.slice(0, -3) : trimmed;
	return `${withoutV1}/alpha`;
}

export function perTokenPricingCost(pricing: unknown): TokenCost {
	if (!pricing || typeof pricing !== "object" || Array.isArray(pricing)) {
		return { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
	}
	const r = pricing as Record<string, unknown>;
	const mul = r.unit === "per_million_tokens" ? 1 : 1_000_000;
	const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v > 0 ? v : 0);
	return {
		input: num(r.prompt) * mul,
		output: num(r.completion) * mul,
		cacheRead: num(r.input_cache_read ?? r.input_cache_reads) * mul,
		cacheWrite: num(r.input_cache_write ?? r.input_cache_writes) * mul,
	};
}

export function isSelectableLiteLLMModelMode(): boolean { return true; }
export function normalizeLiteLLMManagementBaseUrl(baseUrl: string): string { return baseUrl.trim().replace(/\/+$/g, ""); }
export function resolveLiteLLMApi(_entry: Record<string, unknown> | undefined, _id: string, fallbackApi: Api = "openai-completions"): Api {
	return fallbackApi;
}
export async function fetchLiteLLMRichModels(): Promise<unknown[]> { return []; }
export async function fetchLmStudioNativeModelMetadata(): Promise<Map<string, unknown>> { return new Map(); }
export async function fetchOpenRouterChatModels(): Promise<unknown[]> { return []; }
export async function modelsDevCatalogFallback(): Promise<unknown[]> { return []; }

function makeManagerOptions(providerId: string) {
	return () => ({
		providerId,
		staticModels: getBundledModelSlice(providerId),
	});
}

export const abliterationModelManagerOptions = makeManagerOptions("abliteration");
export const aiandModelManagerOptions = makeManagerOptions("aiand");
export const aimlApiModelManagerOptions = makeManagerOptions("aimlapi");
export const alibabaCodingPlanModelManagerOptions = makeManagerOptions("alibaba-coding-plan");
export const alibabaTokenPlanModelManagerOptions = makeManagerOptions("alibaba-token-plan");
export const anthropicModelManagerOptions = makeManagerOptions("anthropic");
export const basetenModelManagerOptions = makeManagerOptions("baseten");
export const bedrockMantleModelManagerOptions = makeManagerOptions("bedrock-mantle");
export const arkaneCloudModelManagerOptions = makeManagerOptions("arkanecloud");
export const neuralwattModelManagerOptions = makeManagerOptions("neuralwatt");
export const bifrostModelManagerOptions = makeManagerOptions("bifrost");
export const cerebrasModelManagerOptions = makeManagerOptions("cerebras");
export const charmHyperModelManagerOptions = makeManagerOptions("charm-hyper");
export const chutesModelManagerOptions = makeManagerOptions("chutes");
export const clinePassModelManagerOptions = makeManagerOptions("cline-pass");
export const cloudflareAiGatewayModelManagerOptions = makeManagerOptions("cloudflare-ai-gateway");
export const commandCodeModelManagerOptions = makeManagerOptions("commandcode");
export const coralbricksModelManagerOptions = makeManagerOptions("coralbricks");
export const coreWeaveModelManagerOptions = makeManagerOptions("coreweave");
export const deepinfraModelManagerOptions = makeManagerOptions("deepinfra");
export const deepseekModelManagerOptions = makeManagerOptions("deepseek");
export const firepassModelManagerOptions = makeManagerOptions("firepass");
export const fireworksModelManagerOptions = makeManagerOptions("fireworks");
export const fireworksNexusModelManagerOptions = makeManagerOptions("fireworks-nexus");
export const githubCopilotModelManagerOptions = makeManagerOptions("github-copilot");
export const gmiCloudModelManagerOptions = makeManagerOptions("gmi-cloud");
export const groqModelManagerOptions = makeManagerOptions("groq");
export const helmcodeModelManagerOptions = makeManagerOptions("helmcode");
export const huggingfaceModelManagerOptions = makeManagerOptions("huggingface");
export const inceptionModelManagerOptions = makeManagerOptions("inception");
export const kiloModelManagerOptions = makeManagerOptions("kilo");
export const kimiCodeModelManagerOptions = makeManagerOptions("kimi-code");
export const litellmModelManagerOptions = makeManagerOptions("litellm");
export const lmStudioModelManagerOptions = makeManagerOptions("lm-studio");
export const metaModelManagerOptions = makeManagerOptions("meta");
export const museCodeModelManagerOptions = makeManagerOptions("muse-code");
export const mistralModelManagerOptions = makeManagerOptions("mistral");
export const modalModelManagerOptions = makeManagerOptions("modal");
export const moonshotModelManagerOptions = makeManagerOptions("moonshot");
export const nanoGptModelManagerOptions = makeManagerOptions("nanogpt");
export const novitaModelManagerOptions = makeManagerOptions("novita");
export const nvidiaModelManagerOptions = makeManagerOptions("nvidia");
export const ollamaModelManagerOptions = makeManagerOptions("ollama");
export const openaiModelManagerOptions = makeManagerOptions("openai");
export const opencodeGoModelManagerOptions = makeManagerOptions("opencode-go");
export const opencodeZenModelManagerOptions = makeManagerOptions("opencode-zen");
export const openrouterModelManagerOptions = makeManagerOptions("openrouter");
export const otariModelManagerOptions = makeManagerOptions("otari");
export const qianfanModelManagerOptions = makeManagerOptions("qianfan");
export const qwenPortalModelManagerOptions = makeManagerOptions("qwen-portal");
export const refuselessModelManagerOptions = makeManagerOptions("refuseless");
export const sakanaModelManagerOptions = makeManagerOptions("sakana");
export const sambanovaModelManagerOptions = makeManagerOptions("sambanova");
export const sarvamModelManagerOptions = makeManagerOptions("sarvam");
export const scalewayModelManagerOptions = makeManagerOptions("scaleway");
export const siliconflowCnModelManagerOptions = makeManagerOptions("siliconflow-cn");
export const siliconflowModelManagerOptions = makeManagerOptions("siliconflow");
export const singularityApiDevModelManagerOptions = makeManagerOptions("singularity-api-dev");
export const singularityApiTechModelManagerOptions = makeManagerOptions("singularity-api-tech");
export const stepfunModelManagerOptions = makeManagerOptions("stepfun");
export const syntheticModelManagerOptions = makeManagerOptions("synthetic");
export const togetherModelManagerOptions = makeManagerOptions("together");
export const umansModelManagerOptions = makeManagerOptions("umans");
export const veniceModelManagerOptions = makeManagerOptions("venice");
export const vercelAiGatewayModelManagerOptions = makeManagerOptions("vercel-ai-gateway");
export const verdaModelManagerOptions = makeManagerOptions("verda");
export const vllmModelManagerOptions = makeManagerOptions("vllm");
export const waferServerlessModelManagerOptions = makeManagerOptions("wafer-serverless");
export const xaiModelManagerOptions = makeManagerOptions("xai");
export const xaiOAuthModelManagerOptions = makeManagerOptions("xai-oauth");
export const xiaomiModelManagerOptions = makeManagerOptions("xiaomi");
export const yoloAutoModelManagerOptions = makeManagerOptions("yolo-auto");
export const zaiModelManagerOptions = makeManagerOptions("zai");
export const zenmuxModelManagerOptions = makeManagerOptions("zenmux");
export const zhipuCodingPlanModelManagerOptions = makeManagerOptions("zhipu-coding-plan");
