import type { Api, Model } from "@oh-my-pi/pi-catalog/types";
import { getBundledModel, getBundledModels } from "@oh-my-pi/pi-catalog/models";
import {
	getDefaultHostBridge,
	onDefaultHostBridgeChange,
	type HostBridge,
	type HostDiscoveredModel,
	type HostProviderEntry,
	type OmpModelOverrideEntry,
	type ProvidersSyncPayload,
} from "../src/host-bridge";

/**
 * Sentinel returned in place of raw API keys when a provider has a key stored
 * in the native iOS Keychain (`hasKey === true`). Raw API keys never cross into JS.
 */
export const NATIVE_KEYCHAIN_SENTINEL = "__NATIVE_KEYCHAIN__";

export interface SanitizedHostProvider {
	id: string;
	kind: string;
	displayName: string;
	baseURL: string;
	defaultModel: string;
	models: string[];
	modelCatalog: HostDiscoveredModel[];
	isLANEndpoint: boolean;
	hasKey: boolean;
	apiKeySentinel: typeof NATIVE_KEYCHAIN_SENTINEL | null;
}

export interface NormalizedModelOverride {
	contextWindow?: number;
	maxTokens?: number;
	reasoning?: boolean;
	cost?: {
		input?: number;
		output?: number;
		cacheRead?: number;
		cacheWrite?: number;
	};
}

export interface ModelConfigInput {
	modelOverrides?: Record<string, Record<string, OmpModelOverrideEntry>>;
	enabledModels?: string[];
	modelProviderOrder?: string[];
	modelRoles?: Record<string, string>;
}

function positiveFiniteInt(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) && Number.isInteger(value) && value > 0
		? value
		: undefined;
}

function nonNegativeFiniteNumber(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;
}

function matchGlob(pattern: string, target: string, caseInsensitive = false): boolean {
	const p = caseInsensitive ? pattern.toLowerCase() : pattern;
	const t = caseInsensitive ? target.toLowerCase() : target;
	let pi = 0;
	let ti = 0;
	let starIdx = -1;
	let matchIdx = 0;

	while (ti < t.length) {
		if (pi < p.length && p[pi] === t[ti]) {
			pi += 1;
			ti += 1;
		} else if (pi < p.length && p[pi] === "*") {
			starIdx = pi;
			matchIdx = ti;
			pi += 1;
		} else if (starIdx !== -1) {
			pi = starIdx + 1;
			matchIdx += 1;
			ti = matchIdx;
		} else {
			return false;
		}
	}

	while (pi < p.length && p[pi] === "*") {
		pi += 1;
	}
	return pi === p.length;
}

function normalizeModelOverrideEntry(raw: unknown): NormalizedModelOverride | undefined {
	if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
	const obj = raw as Record<string, unknown>;
	const contextWindow = positiveFiniteInt(obj.contextWindow);
	const maxTokens = positiveFiniteInt(obj.maxTokens);
	const reasoning = typeof obj.reasoning === "boolean" ? obj.reasoning : undefined;

	const rawCost =
		obj.cost && typeof obj.cost === "object" && !Array.isArray(obj.cost)
			? (obj.cost as Record<string, unknown>)
			: undefined;
	const input = nonNegativeFiniteNumber(rawCost?.input ?? obj.inputCostPerMillion);
	const output = nonNegativeFiniteNumber(rawCost?.output ?? obj.outputCostPerMillion);
	const cacheRead = nonNegativeFiniteNumber(rawCost?.cacheRead ?? obj.cacheReadCostPerMillion);
	const cacheWrite = nonNegativeFiniteNumber(rawCost?.cacheWrite ?? obj.cacheWriteCostPerMillion);

	const cost: NormalizedModelOverride["cost"] = {};
	if (input !== undefined) cost.input = input;
	if (output !== undefined) cost.output = output;
	if (cacheRead !== undefined) cost.cacheRead = cacheRead;
	if (cacheWrite !== undefined) cost.cacheWrite = cacheWrite;
	const hasCost = Object.keys(cost).length > 0;

	if (
		contextWindow === undefined &&
		maxTokens === undefined &&
		reasoning === undefined &&
		!hasCost
	) {
		return undefined;
	}

	const normalized: NormalizedModelOverride = {};
	if (contextWindow !== undefined) normalized.contextWindow = contextWindow;
	if (maxTokens !== undefined) normalized.maxTokens = maxTokens;
	if (reasoning !== undefined) normalized.reasoning = reasoning;
	if (hasCost) normalized.cost = cost;
	return normalized;
}

function normalizeModelOverrides(
	rawOverrides: Record<string, Record<string, OmpModelOverrideEntry>> | undefined,
): Record<string, Record<string, NormalizedModelOverride>> {
	if (!rawOverrides || typeof rawOverrides !== "object" || Array.isArray(rawOverrides)) {
		return {};
	}
	const result: Record<string, Record<string, NormalizedModelOverride>> = {};
	for (const [rawProviderKey, rawModelMap] of Object.entries(rawOverrides)) {
		const providerKey = rawProviderKey.trim();
		if (!providerKey || !rawModelMap || typeof rawModelMap !== "object" || Array.isArray(rawModelMap)) continue;
		const modelMap: Record<string, NormalizedModelOverride> = {};
		for (const [rawModelId, rawEntry] of Object.entries(rawModelMap)) {
			const modelId = rawModelId.trim();
			if (!modelId) continue;
			const entry = normalizeModelOverrideEntry(rawEntry);
			if (entry) {
				modelMap[modelId] = entry;
			}
		}
		if (Object.keys(modelMap).length > 0) {
			result[providerKey] = modelMap;
		}
	}
	return result;
}

function mergeNormalizedOverride(
	base: NormalizedModelOverride | undefined,
	next: NormalizedModelOverride,
): NormalizedModelOverride {
	if (!base) {
		return {
			...next,
			...(next.cost ? { cost: { ...next.cost } } : {}),
		};
	}
	const mergedCost =
		base.cost || next.cost
			? {
					...(base.cost ?? {}),
					...(next.cost ?? {}),
				}
			: undefined;
	return {
		...base,
		...next,
		...(mergedCost ? { cost: mergedCost } : {}),
	};
}

function applyProviderBucketOverrides(
	current: NormalizedModelOverride | undefined,
	bucket: Record<string, NormalizedModelOverride> | undefined,
	modelId: string,
): NormalizedModelOverride | undefined {
	if (!bucket) return current;
	let result = current;
	const wildcards: Array<[string, NormalizedModelOverride]> = [];
	for (const [pattern, entry] of Object.entries(bucket)) {
		if (pattern === modelId) continue;
		if (pattern.includes("*") && matchGlob(pattern, modelId)) {
			wildcards.push([pattern, entry]);
		}
	}
	// Apply less-specific wildcard patterns (e.g. "*") before more-specific prefixes (e.g. "claude-*").
	wildcards.sort((a, b) => a[0].replace(/\*/g, "").length - b[0].replace(/\*/g, "").length);
	for (const [, entry] of wildcards) {
		result = mergeNormalizedOverride(result, entry);
	}
	if (Object.hasOwn(bucket, modelId)) {
		result = mergeNormalizedOverride(result, bucket[modelId]!);
	}
	return result;
}

function resolveOverrideForModel(
	overrides: Record<string, Record<string, NormalizedModelOverride>>,
	provider: SanitizedHostProvider,
	modelId: string,
): NormalizedModelOverride | undefined {
	let resolved: NormalizedModelOverride | undefined;
	const kindLower = provider.kind.trim().toLowerCase();
	const idLower = provider.id.trim().toLowerCase();

	if (Object.hasOwn(overrides, "*")) {
		resolved = applyProviderBucketOverrides(resolved, overrides["*"], modelId);
	}
	for (const [providerKey, bucket] of Object.entries(overrides)) {
		if (providerKey === "*" || providerKey === provider.id) continue;
		if (providerKey.toLowerCase() === kindLower) {
			resolved = applyProviderBucketOverrides(resolved, bucket, modelId);
		}
	}
	for (const [providerKey, bucket] of Object.entries(overrides)) {
		if (providerKey === "*" || providerKey === provider.id) continue;
		if (providerKey.toLowerCase() === idLower && providerKey.toLowerCase() !== kindLower) {
			resolved = applyProviderBucketOverrides(resolved, bucket, modelId);
		}
	}
	if (Object.hasOwn(overrides, provider.id)) {
		resolved = applyProviderBucketOverrides(resolved, overrides[provider.id], modelId);
	}
	return resolved;
}

function sanitizeModelCatalog(rawCatalog: unknown): HostDiscoveredModel[] {
	if (!Array.isArray(rawCatalog)) return [];
	const seen = new Set<string>();
	const catalog: HostDiscoveredModel[] = [];
	for (const item of rawCatalog) {
		if (!item || typeof item !== "object") continue;
		const raw = item as Record<string, unknown>;
		const id = typeof raw.id === "string" ? raw.id.trim() : "";
		if (!id || seen.has(id)) continue;
		seen.add(id);

		const entry: HostDiscoveredModel = { id };
		const name = typeof raw.name === "string" ? raw.name.trim() : "";
		if (name) entry.name = name;

		const contextWindow = positiveFiniteInt(raw.contextWindow);
		if (contextWindow !== undefined) entry.contextWindow = contextWindow;

		const maxTokens = positiveFiniteInt(raw.maxTokens);
		if (maxTokens !== undefined) entry.maxTokens = maxTokens;

		if (typeof raw.reasoning === "boolean") entry.reasoning = raw.reasoning;
		if (typeof raw.vision === "boolean") entry.vision = raw.vision;

		const inputCost = nonNegativeFiniteNumber(raw.inputCostPerMillion);
		if (inputCost !== undefined) entry.inputCostPerMillion = inputCost;

		const outputCost = nonNegativeFiniteNumber(raw.outputCostPerMillion);
		if (outputCost !== undefined) entry.outputCostPerMillion = outputCost;

		const cacheReadCost = nonNegativeFiniteNumber(raw.cacheReadCostPerMillion);
		if (cacheReadCost !== undefined) entry.cacheReadCostPerMillion = cacheReadCost;

		const cacheWriteCost = nonNegativeFiniteNumber(raw.cacheWriteCostPerMillion);
		if (cacheWriteCost !== undefined) entry.cacheWriteCostPerMillion = cacheWriteCost;

		catalog.push(entry);
	}
	return catalog;
}

function inferApiFromKind(kind: string): Api {
	switch (kind.toLowerCase()) {
		case "anthropic":
			return "anthropic-messages";
		case "google":
		case "gemini":
		case "googlegemini":
			return "google-generative-ai";
		case "openrouter":
			return "openrouter";
		case "ollama":
		case "ollama-chat":
			return "ollama-chat";
		case "openai":
			return "openai-responses";
		default:
			return "openai-completions";
	}
}

function catalogProviderForKind(kind: string, providerId: string): string {
	const k = kind.toLowerCase();
	if (k === "anthropic" || providerId === "anthropic") return "anthropic";
	if (k === "google" || k === "gemini" || k === "googlegemini" || providerId === "google") return "google";
	if (k === "openrouter" || providerId === "openrouter") return "openrouter";
	if (k === "mistral" || providerId === "mistral") return "mistral";
	if (k === "ollama" || k === "ollama-cloud") return "ollama-cloud";
	if (k === "local") return "local";
	if (k === "openai" || providerId === "openai") return "openai";
	return providerId;
}

function buildModelEntry(
	provider: SanitizedHostProvider,
	modelId: string,
	discovered?: HostDiscoveredModel,
	override?: NormalizedModelOverride,
): Model {
	const catalogProvider = catalogProviderForKind(provider.kind, provider.id);
	const bundled =
		getBundledModel(catalogProvider, modelId) ??
		getBundledModel(provider.id, modelId);

	const baseModel: Model = bundled
		? ({
				...bundled,
				id: modelId,
				provider: provider.id,
				baseUrl: provider.baseURL || bundled.baseUrl,
			} as Model)
		: ({
				id: modelId,
				name: modelId,
				api: inferApiFromKind(provider.kind),
				provider: provider.id,
				baseUrl: provider.baseURL || "",
				reasoning: false,
				input: ["text"],
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				contextWindow: 128_000,
				maxTokens: 8_192,
				identity: { class: "unknown", family: modelId },
			} as unknown as Model);

	let result = baseModel;

	if (discovered) {
		const discoveredName = typeof discovered.name === "string" ? discovered.name.trim() : "";
		const contextWindow = positiveFiniteInt(discovered.contextWindow) ?? result.contextWindow;
		const maxTokens = positiveFiniteInt(discovered.maxTokens) ?? result.maxTokens;
		const reasoning = typeof discovered.reasoning === "boolean" ? discovered.reasoning : result.reasoning;
		const input: Model["input"] =
			discovered.vision === true
				? ["text", "image"]
				: discovered.vision === false
					? ["text"]
					: [...result.input];

		const baseCost = result.cost ?? { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
		const cost = {
			input: nonNegativeFiniteNumber(discovered.inputCostPerMillion) ?? baseCost.input,
			output: nonNegativeFiniteNumber(discovered.outputCostPerMillion) ?? baseCost.output,
			cacheRead: nonNegativeFiniteNumber(discovered.cacheReadCostPerMillion) ?? baseCost.cacheRead,
			cacheWrite: nonNegativeFiniteNumber(discovered.cacheWriteCostPerMillion) ?? baseCost.cacheWrite,
		};

		result = {
			...result,
			name: discoveredName || result.name,
			contextWindow,
			maxTokens,
			reasoning,
			input,
			cost,
		} as Model;
	}

	if (override) {
		const contextWindow = positiveFiniteInt(override.contextWindow) ?? result.contextWindow;
		const maxTokens = positiveFiniteInt(override.maxTokens) ?? result.maxTokens;
		const reasoning = typeof override.reasoning === "boolean" ? override.reasoning : result.reasoning;
		const baseCost = result.cost ?? { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
		const cost = override.cost
			? {
					input: nonNegativeFiniteNumber(override.cost.input) ?? baseCost.input,
					output: nonNegativeFiniteNumber(override.cost.output) ?? baseCost.output,
					cacheRead: nonNegativeFiniteNumber(override.cost.cacheRead) ?? baseCost.cacheRead,
					cacheWrite: nonNegativeFiniteNumber(override.cost.cacheWrite) ?? baseCost.cacheWrite,
				}
			: baseCost;

		result = {
			...result,
			contextWindow,
			maxTokens,
			reasoning,
			cost,
		} as Model;
	}

	return result;
}

function sanitizeProviderEntry(raw: HostProviderEntry): SanitizedHostProvider {
	const hasKey = Boolean(raw.hasKey);
	const seen = new Set<string>();
	const models: string[] = [];
	for (const m of Array.isArray(raw.models) ? raw.models : []) {
		const trimmed = typeof m === "string" ? m.trim() : "";
		if (trimmed && !seen.has(trimmed)) {
			seen.add(trimmed);
			models.push(trimmed);
		}
	}
	const defaultModel = typeof raw.defaultModel === "string" ? raw.defaultModel.trim() : "";
	if (defaultModel && !seen.has(defaultModel)) {
		seen.add(defaultModel);
		models.unshift(defaultModel);
	}
	const modelCatalog = sanitizeModelCatalog(raw.modelCatalog);
	return {
		id: String(raw.id ?? ""),
		kind: String(raw.kind ?? "custom"),
		displayName: String(raw.displayName ?? raw.id ?? ""),
		baseURL: String(raw.baseURL ?? ""),
		defaultModel,
		models,
		modelCatalog,
		isLANEndpoint: Boolean(raw.isLANEndpoint),
		hasKey,
		apiKeySentinel: hasKey ? NATIVE_KEYCHAIN_SENTINEL : null,
	};
}

export class ModelRegistryShim {
	#providers = new Map<string, SanitizedHostProvider>();
	#modelsByProvider = new Map<string, Model[]>();
	#selectedProviderId: string | null = null;
	#selectedModelId: string | null = null;
	#listeners = new Set<() => void>();
	#explicitBridge: HostBridge | null = null;
	#unsubSync: (() => void) | null = null;
	#modelOverrides: Record<string, Record<string, NormalizedModelOverride>> = {};
	#enabledModels: string[] = [];
	#modelProviderOrder: string[] = [];
	#modelRoles: Record<string, string> = {};

	constructor(bridge?: HostBridge) {
		this.#explicitBridge = bridge ?? null;
		this.#bindBridge(bridge ?? getDefaultHostBridge());
		if (!bridge) {
			onDefaultHostBridgeChange(next => {
				if (!this.#explicitBridge) this.#bindBridge(next);
			});
		}
	}

	#bridge(): HostBridge {
		return this.#explicitBridge ?? getDefaultHostBridge();
	}

	#bindBridge(bridge: HostBridge): void {
		this.#unsubSync?.();
		this.#unsubSync = bridge.onProvidersSync(payload => {
			this.syncProviders(payload);
		});
	}

	setBridge(bridge: HostBridge | null): void {
		this.#explicitBridge = bridge;
		this.#bindBridge(bridge ?? getDefaultHostBridge());
	}

	syncProviders(payload: ProvidersSyncPayload): void {
		const prevSelectedProviderId = this.#selectedProviderId;
		this.#providers.clear();
		this.#modelsByProvider.clear();

		for (const raw of payload.providers ?? []) {
			if (!raw || typeof raw.id !== "string" || !raw.id) continue;
			const provider = sanitizeProviderEntry(raw);
			this.#providers.set(provider.id, provider);

			let built: Model[];
			if (provider.modelCatalog.length > 0) {
				const discoveredIds = new Set(provider.modelCatalog.map(m => m.id));
				built = [];
				if (provider.defaultModel && !discoveredIds.has(provider.defaultModel)) {
					built.push(
						buildModelEntry(
							provider,
							provider.defaultModel,
							undefined,
							resolveOverrideForModel(this.#modelOverrides, provider, provider.defaultModel),
						),
					);
				}
				for (const discovered of provider.modelCatalog) {
					built.push(
						buildModelEntry(
							provider,
							discovered.id,
							discovered,
							resolveOverrideForModel(this.#modelOverrides, provider, discovered.id),
						),
					);
				}
			} else if (provider.models.length > 0) {
				built = provider.models.map(id =>
					buildModelEntry(
						provider,
						id,
						undefined,
						resolveOverrideForModel(this.#modelOverrides, provider, id),
					),
				);
			} else {
				const catalogProvider = catalogProviderForKind(provider.kind, provider.id);
				const curated = getBundledModels(catalogProvider);
				const modelIds = curated.map(m => m.id);
				if (modelIds.length > 0 && !provider.defaultModel) {
					provider.defaultModel = modelIds[0]!;
				}
				built = modelIds.map(id =>
					buildModelEntry(
						provider,
						id,
						undefined,
						resolveOverrideForModel(this.#modelOverrides, provider, id),
					),
				);
			}
			this.#modelsByProvider.set(provider.id, built);
		}

		const nextSelected = payload.selectedProviderId ?? null;
		if (nextSelected && this.#providers.has(nextSelected)) {
			this.#selectedProviderId = nextSelected;
		} else if (!this.#selectedProviderId || !this.#providers.has(this.#selectedProviderId)) {
			this.#selectedProviderId = this.#providers.keys().next().value ?? null;
		}

		if (this.#selectedProviderId) {
			const p = this.#providers.get(this.#selectedProviderId);
			const list = this.#modelsByProvider.get(this.#selectedProviderId) ?? [];
			const explicitModelId =
				typeof payload.selectedModelId === "string" ? payload.selectedModelId.trim() : "";
			if (explicitModelId && list.some(m => m.id === explicitModelId)) {
				this.#selectedModelId = explicitModelId;
			} else {
				const keepCurrent =
					prevSelectedProviderId === this.#selectedProviderId &&
					this.#selectedModelId &&
					list.some(m => m.id === this.#selectedModelId);
				if (!keepCurrent) {
					this.#selectedModelId = p?.defaultModel || list[0]?.id || null;
				}
			}
		} else {
			this.#selectedModelId = null;
		}

		this.#emitChange();
	}

	applyModelConfig(config: ModelConfigInput): void {
		if (!config || typeof config !== "object") return;

		if ("modelOverrides" in config && config.modelOverrides !== undefined) {
			this.#modelOverrides = normalizeModelOverrides(config.modelOverrides);
		}
		if ("enabledModels" in config && config.enabledModels !== undefined) {
			this.#enabledModels = Array.isArray(config.enabledModels)
				? config.enabledModels
						.map(v => (typeof v === "string" ? v.trim() : ""))
						.filter(Boolean)
				: [];
		}
		if ("modelProviderOrder" in config && config.modelProviderOrder !== undefined) {
			this.#modelProviderOrder = Array.isArray(config.modelProviderOrder)
				? config.modelProviderOrder
						.map(v => (typeof v === "string" ? v.trim() : ""))
						.filter(Boolean)
				: [];
		}
		if ("modelRoles" in config && config.modelRoles !== undefined) {
			const roles: Record<string, string> = {};
			if (config.modelRoles && typeof config.modelRoles === "object" && !Array.isArray(config.modelRoles)) {
				for (const [role, spec] of Object.entries(config.modelRoles)) {
					const cleanRole = role.trim();
					const cleanSpec = typeof spec === "string" ? spec.trim() : "";
					if (cleanRole && cleanSpec) {
						roles[cleanRole] = cleanSpec;
					}
				}
			}
			this.#modelRoles = roles;
		}

		// Re-apply overrides immediately to already-synced models in memory.
		for (const [providerId, existingModels] of this.#modelsByProvider) {
			const provider = this.#providers.get(providerId);
			if (!provider) continue;
			const rebuilt = existingModels.map(m => {
				const discovered = provider.modelCatalog.find(d => d.id === m.id);
				const override = resolveOverrideForModel(this.#modelOverrides, provider, m.id);
				return buildModelEntry(provider, m.id, discovered, override);
			});
			this.#modelsByProvider.set(providerId, rebuilt);
		}

		this.#emitChange();
	}

	getAppliedOverrides(): Record<string, Record<string, NormalizedModelOverride>> {
		const copy: Record<string, Record<string, NormalizedModelOverride>> = {};
		for (const [providerKey, models] of Object.entries(this.#modelOverrides)) {
			copy[providerKey] = {};
			for (const [modelId, entry] of Object.entries(models)) {
				copy[providerKey][modelId] = {
					...entry,
					...(entry.cost ? { cost: { ...entry.cost } } : {}),
				};
			}
		}
		return copy;
	}

	getModelRoles(): Record<string, string> {
		return { ...this.#modelRoles };
	}

	getEnabledModels(): string[] {
		return [...this.#enabledModels];
	}

	getModelProviderOrder(): string[] {
		return [...this.#modelProviderOrder];
	}

	getProviders(): SanitizedHostProvider[] {
		const list = Array.from(this.#providers.values());
		if (this.#modelProviderOrder.length === 0) return list;
		const orderLower = this.#modelProviderOrder.map(item => item.toLowerCase());
		const rankOf = (provider: SanitizedHostProvider): number => {
			const idLower = provider.id.trim().toLowerCase();
			const kindLower = provider.kind.trim().toLowerCase();
			let best = Number.POSITIVE_INFINITY;
			for (let i = 0; i < orderLower.length; i++) {
				const entry = orderLower[i]!;
				if (entry === idLower || entry === kindLower) {
					best = i;
					break;
				}
			}
			return best;
		};
		return list
			.map((provider, index) => ({ provider, index, rank: rankOf(provider) }))
			.sort((a, b) => {
				if (a.rank !== b.rank) return a.rank < b.rank ? -1 : 1;
				return a.index - b.index;
			})
			.map(item => item.provider);
	}

	getProvider(providerId: string): SanitizedHostProvider | undefined {
		return this.#providers.get(providerId);
	}

	getSelectedProviderId(): string | null {
		return this.#selectedProviderId;
	}

	getSelectedModelId(): string | null {
		return this.#selectedModelId;
	}

	getSelectedModel(): Model | undefined {
		if (!this.#selectedProviderId || !this.#selectedModelId) return undefined;
		return this.findModel(this.#selectedProviderId, this.#selectedModelId);
	}

	#matchesEnabledModels(model: Model): boolean {
		if (this.#enabledModels.length === 0) return true;
		if (this.#selectedProviderId === model.provider && this.#selectedModelId === model.id) {
			return true;
		}
		const fullSpec = `${model.provider}/${model.id}`;
		const provider = this.#providers.get(model.provider);
		const kindSpec = provider ? `${provider.kind}/${model.id}` : null;
		for (const pattern of this.#enabledModels) {
			if (matchGlob(pattern, model.id, true)) return true;
			if (pattern.includes("/")) {
				if (matchGlob(pattern, fullSpec, true)) return true;
				if (kindSpec && matchGlob(pattern, kindSpec, true)) return true;
			}
		}
		return false;
	}

	getAvailableModels(providerId?: string): Model[] {
		if (providerId) {
			const list = this.#modelsByProvider.get(providerId) ?? [];
			return list.filter(m => this.#matchesEnabledModels(m));
		}
		const all: Model[] = [];
		for (const provider of this.getProviders()) {
			if (provider.hasKey || provider.isLANEndpoint) {
				const list = this.#modelsByProvider.get(provider.id) ?? [];
				for (const m of list) {
					if (this.#matchesEnabledModels(m)) {
						all.push(m);
					}
				}
			}
		}
		return all;
	}

	getAllModels(): Model[] {
		const all: Model[] = [];
		for (const models of this.#modelsByProvider.values()) {
			all.push(...models);
		}
		return all;
	}

	findModel(providerId: string, modelId: string): Model | undefined {
		const models = this.#modelsByProvider.get(providerId);
		if (models) {
			const exact = models.find(m => m.id === modelId);
			if (exact) return exact;
		}
		const provider = this.#providers.get(providerId);
		if (provider) {
			const discovered = provider.modelCatalog.find(m => m.id === modelId);
			return buildModelEntry(
				provider,
				modelId,
				discovered,
				resolveOverrideForModel(this.#modelOverrides, provider, modelId),
			);
		}
		return undefined;
	}

	resolveModelSpec(spec: string): Model | undefined {
		const trimmed = spec.trim();
		if (!trimmed) return undefined;
		const slash = trimmed.indexOf("/");
		if (slash > 0) {
			const providerId = trimmed.slice(0, slash);
			const modelId = trimmed.slice(slash + 1);
			return this.findModel(providerId, modelId);
		}
		if (this.#selectedProviderId) {
			const selectedMatch = this.#modelsByProvider.get(this.#selectedProviderId)?.find(m => m.id === trimmed);
			if (selectedMatch) return selectedMatch;
		}
		for (const models of this.#modelsByProvider.values()) {
			const match = models.find(m => m.id === trimmed);
			if (match) return match;
		}
		return undefined;
	}

	getApiKey(providerId: string): string | undefined {
		const provider = this.#providers.get(providerId);
		if (!provider || !provider.hasKey) return undefined;
		return NATIVE_KEYCHAIN_SENTINEL;
	}

	isAuthenticated(providerId: string): boolean {
		const provider = this.#providers.get(providerId);
		return Boolean(provider && (provider.hasKey || provider.isLANEndpoint));
	}

	selectModel(providerId: string, modelId: string): Model {
		this.#selectedProviderId = providerId;
		this.#selectedModelId = modelId;

		let resolved = this.findModel(providerId, modelId);
		if (!resolved) {
			const syntheticProvider: SanitizedHostProvider = {
				id: providerId,
				kind: "custom",
				displayName: providerId,
				baseURL: "",
				defaultModel: modelId,
				models: [modelId],
				modelCatalog: [],
				isLANEndpoint: false,
				hasKey: false,
				apiKeySentinel: null,
			};
			resolved = buildModelEntry(syntheticProvider, modelId);
		} else {
			const list = this.#modelsByProvider.get(providerId);
			if (list && !list.some(m => m.id === modelId)) {
				list.push(resolved);
			}
		}

		this.#bridge().emitModelChanged(providerId, modelId);
		this.#emitChange();
		return resolved;
	}

	setSelectedModelSilently(providerId: string, modelId: string): void {
		this.#selectedProviderId = providerId;
		this.#selectedModelId = modelId;
	}

	onChange(listener: () => void): () => void {
		this.#listeners.add(listener);
		return () => {
			this.#listeners.delete(listener);
		};
	}

	#emitChange(): void {
		for (const listener of this.#listeners) listener();
	}

	resetForTest(): void {
		this.#providers.clear();
		this.#modelsByProvider.clear();
		this.#selectedProviderId = null;
		this.#selectedModelId = null;
		this.#modelOverrides = {};
		this.#enabledModels = [];
		this.#modelProviderOrder = [];
		this.#modelRoles = {};
		this.#explicitBridge = null;
		this.#bindBridge(getDefaultHostBridge());
		this.#emitChange();
	}
}

export const modelRegistryShim = new ModelRegistryShim();
