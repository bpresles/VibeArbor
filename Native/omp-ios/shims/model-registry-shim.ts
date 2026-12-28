import type { Api, Model } from "@oh-my-pi/pi-catalog/types";
import { getBundledModel, getBundledModels } from "@oh-my-pi/pi-catalog/models";
import {
	getDefaultHostBridge,
	onDefaultHostBridgeChange,
	type HostBridge,
	type HostProviderEntry,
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
	isLANEndpoint: boolean;
	hasKey: boolean;
	apiKeySentinel: typeof NATIVE_KEYCHAIN_SENTINEL | null;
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

function buildModelEntry(provider: SanitizedHostProvider, modelId: string): Model {
	const catalogProvider = catalogProviderForKind(provider.kind, provider.id);
	const bundled =
		getBundledModel(catalogProvider, modelId) ??
		getBundledModel(provider.id, modelId);

	if (bundled) {
		return {
			...bundled,
			id: modelId,
			provider: provider.id,
			baseUrl: provider.baseURL || bundled.baseUrl,
		} as Model;
	}

	return {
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
	} as unknown as Model;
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
	return {
		id: String(raw.id ?? ""),
		kind: String(raw.kind ?? "custom"),
		displayName: String(raw.displayName ?? raw.id ?? ""),
		baseURL: String(raw.baseURL ?? ""),
		defaultModel,
		models,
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

			let modelIds = provider.models;
			if (modelIds.length === 0) {
				const catalogProvider = catalogProviderForKind(provider.kind, provider.id);
				const curated = getBundledModels(catalogProvider);
				modelIds = curated.map(m => m.id);
				if (modelIds.length > 0 && !provider.defaultModel) {
					provider.defaultModel = modelIds[0]!;
				}
			}
			const built = modelIds.map(id => buildModelEntry(provider, id));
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
			const keepCurrent =
				prevSelectedProviderId === this.#selectedProviderId &&
				this.#selectedModelId &&
				list.some(m => m.id === this.#selectedModelId);
			if (!keepCurrent) {
				this.#selectedModelId = p?.defaultModel || list[0]?.id || null;
			}
		} else {
			this.#selectedModelId = null;
		}

		this.#emitChange();
	}

	getProviders(): SanitizedHostProvider[] {
		return Array.from(this.#providers.values());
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

	getAvailableModels(providerId?: string): Model[] {
		if (providerId) {
			return [...(this.#modelsByProvider.get(providerId) ?? [])];
		}
		const all: Model[] = [];
		for (const [id, provider] of this.#providers) {
			if (provider.hasKey || provider.isLANEndpoint) {
				all.push(...(this.#modelsByProvider.get(id) ?? []));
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
			return buildModelEntry(provider, modelId);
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
		this.#explicitBridge = null;
		this.#bindBridge(getDefaultHostBridge());
		this.#emitChange();
	}
}

export const modelRegistryShim = new ModelRegistryShim();
