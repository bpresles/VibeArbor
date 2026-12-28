/**
 * Lean `packages/catalog/src/hosts.ts` stub for OmpRuntime-M7.
 * Keeps all BYOK / LAN host classification real while returning false/empty for Bedrock & Vertex predicates.
 */
interface HostClassSpec {
	readonly providers?: readonly string[];
	readonly providerPrefixes?: readonly string[];
	readonly urlMarkers: readonly string[];
}

export const KNOWN_HOSTS = {
	openai: { providers: ["openai"], urlMarkers: ["api.openai.com"] },
	openaiCodex: { urlMarkers: ["chatgpt.com/backend-api", "chat.openai.com/backend-api"] },
	azureOpenAI: {
		providers: ["azure"],
		urlMarkers: [".openai.azure.com", "azure.com/openai", "models.inference.ai.azure.com"],
	},
	openrouter: { providers: ["openrouter"], urlMarkers: ["openrouter.ai"] },
	vercelAIGateway: { providers: ["vercel-ai-gateway"], urlMarkers: ["ai-gateway.vercel.sh"] },
	githubCopilot: { providers: ["github-copilot"], urlMarkers: ["githubcopilot.com", "copilot-api."] },
	anthropic: { providers: ["anthropic"], urlMarkers: ["api.anthropic.com"] },
	deepseekDirect: { providers: ["deepseek"], urlMarkers: ["api.deepseek.com"] },
	deepseekFamily: { providers: ["deepseek"], urlMarkers: ["deepseek.com"] },
	cerebras: { providers: ["cerebras"], urlMarkers: ["cerebras.ai"] },
	zai: { providers: ["zai"], urlMarkers: ["api.z.ai"] },
	zhipu: { providers: ["zhipu-coding-plan"], urlMarkers: ["open.bigmodel.cn"] },
	kilo: { providers: ["kilo"], urlMarkers: ["api.kilo.ai"] },
	alibabaDashscope: {
		providers: ["alibaba-coding-plan", "alibaba-token-plan"],
		urlMarkers: ["dashscope", "token-plan."],
	},
	umans: { providers: ["umans"], urlMarkers: ["api.code.umans.ai"] },
	xiaomi: { providers: ["xiaomi"], providerPrefixes: ["xiaomi-token-plan-"], urlMarkers: ["xiaomimimo.com"] },
	xai: { providers: ["xai", "xai-oauth"], urlMarkers: ["api.x.ai"] },
	mistral: { providers: ["mistral"], urlMarkers: ["mistral.ai", "/publishers/mistralai/"] },
	together: { providers: ["together"], urlMarkers: ["api.together.xyz"] },
	baseten: { providers: ["baseten"], urlMarkers: ["baseten.co"] },
	fireworks: { urlMarkers: ["fireworks.ai"] },
	groq: { providers: ["groq"], urlMarkers: ["api.groq.com"] },
	minimax: {
		providers: ["minimax", "minimax-cn", "minimax-code", "minimax-code-cn"],
		urlMarkers: ["api.minimax.io", "api.minimaxi.com", "api.minimax.cn"],
	},
	qwenPortal: { providers: ["qwen-portal"], urlMarkers: ["portal.qwen.ai"] },
	nvidia: { providers: ["nvidia"], urlMarkers: ["integrate.api.nvidia.com"] },
	venice: { providers: ["venice"], urlMarkers: ["api.venice.ai"] },
	moonshotNative: {
		providers: ["moonshot", "kimi-code", "kimi-code-global"],
		urlMarkers: ["api.moonshot.ai", "api.kimi.com", "api.kimi.ai"],
	},
	googleAistudio: { providers: [], urlMarkers: ["generativelanguage.googleapis.com"] },
	opencode: { providers: ["opencode-go", "opencode-zen"], urlMarkers: ["opencode.ai"] },
	zenmux: { providers: ["zenmux"], urlMarkers: ["zenmux.ai"] },
	chutes: { urlMarkers: ["chutes.ai"] },
} as const satisfies Record<string, HostClassSpec>;

export type KnownHost = keyof typeof KNOWN_HOSTS;

const MAX_URL_HOST_MATCHES = 512;
const urlHostMatches = new Map<string, Map<KnownHost, boolean>>();

function getUrlHostMatches(baseUrl: string): Map<KnownHost, boolean> {
	let matches = urlHostMatches.get(baseUrl);
	if (matches !== undefined) return matches;
	if (urlHostMatches.size === MAX_URL_HOST_MATCHES) urlHostMatches.clear();
	matches = new Map<KnownHost, boolean>();
	urlHostMatches.set(baseUrl, matches);
	return matches;
}

function includesAsciiCaseInsensitive(value: string, lowerNeedle: string): boolean {
	const needleLength = lowerNeedle.length;
	const end = value.length - needleLength;
	for (let start = 0; start <= end; start++) {
		let offset = 0;
		for (; offset < needleLength; offset++) {
			if ((value.charCodeAt(start + offset) | 0x20) !== lowerNeedle.charCodeAt(offset)) break;
		}
		if (offset === needleLength) return true;
	}
	return false;
}

export function hostMatchesUrl(baseUrl: string | undefined, host: KnownHost): boolean {
	if (!baseUrl) return false;
	const matches = getUrlHostMatches(baseUrl);
	const cached = matches.get(host);
	if (cached !== undefined) return cached;
	const spec: HostClassSpec = KNOWN_HOSTS[host];
	for (const marker of spec.urlMarkers) {
		if (includesAsciiCaseInsensitive(baseUrl, marker)) {
			matches.set(host, true);
			return true;
		}
	}
	matches.set(host, false);
	return false;
}

function matchesProvider(id: string, spec: HostClassSpec): boolean {
	if (spec.providers) {
		for (const provider of spec.providers) {
			if (id === provider) return true;
		}
	}
	if (spec.providerPrefixes) {
		for (const prefix of spec.providerPrefixes) {
			if (id.startsWith(prefix)) return true;
		}
	}
	return false;
}

export function modelMatchesHost(model: { provider: string; baseUrl: string }, host: KnownHost): boolean {
	return matchesProvider(model.provider, KNOWN_HOSTS[host]) || hostMatchesUrl(model.baseUrl, host);
}

export function classifyEndpointHosts(provider: string, baseUrl: string) {
	const url: Record<string, boolean> = Object.create(null);
	const model: Record<string, boolean> = Object.create(null);
	for (const host in KNOWN_HOSTS) {
		const key = host as KnownHost;
		url[key] = hostMatchesUrl(baseUrl, key);
		model[key] = url[key] || matchesProvider(provider, KNOWN_HOSTS[key]);
	}
	return { url, model } as { url: Record<KnownHost, boolean>; model: Record<KnownHost, boolean> };
}

export function resolveVertexEndpointHost(): string { return ""; }
export function hasVertexUrlTemplate(): boolean { return false; }
export function vertexUrlTemplateValues(): undefined { return undefined; }
export function isVertexExpressOpenAIUrl(): boolean { return false; }
export function isVertexRawPredictUrl(): boolean { return false; }
export function isVertexAnthropicRawPredictUrl(): boolean { return false; }
export function isBedrockRouteUrl(): boolean { return false; }
export function isBedrockOpenAIUrl(): boolean { return false; }

export function hasLocalLoopbackBaseUrl(
	baseUrl: string | undefined,
	options?: { stripTrailingDot?: boolean },
): boolean {
	if (!baseUrl) return false;
	let hostname: string;
	try {
		hostname = new URL(baseUrl).hostname.toLowerCase();
		if (options?.stripTrailingDot !== false && hostname.endsWith(".")) hostname = hostname.slice(0, -1);
	} catch {
		return false;
	}
	if (
		hostname === "localhost" ||
		hostname === "127.0.0.1" ||
		hostname === "0.0.0.0" ||
		hostname === "::1" ||
		hostname === "[::1]"
	) {
		return true;
	}
	if (hostname.startsWith("10.") || hostname.startsWith("192.168.")) return true;
	if (/^172\.(1[6-9]|2[0-9]|3[01])\./.test(hostname)) return true;
	if (hostname.endsWith(".local")) return true;
	return false;
}
