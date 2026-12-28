// Lightweight browser shim replacing the 1.4 MB bundled `models.json` catalog.
// VibeArbor routes all LLM requests natively through Swift `UnifiedLLMClient`.
export function getBundledCatalogHash(): string { return "ios-b2-shim"; }
export function isGeneratedProvider(): boolean { return false; }
export function getBundledModel(provider: string, modelId: string) {
	return {
		id: modelId || "default",
		name: modelId || "default",
		api: "openai-completions",
		provider: provider || "byok",
		baseUrl: "",
		reasoning: false,
		input: ["text"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow: 128_000,
		maxTokens: 8_192,
	};
}
export function resolveBundledModelSpec() { return undefined; }
export function getBundledProviders(): readonly string[] { return []; }
export function getBundledModels(): any[] { return []; }
export function getBundledModelSlice(): readonly any[] { return []; }
export function isBundledModelSlice(): boolean { return false; }
export function getBundledProviderModelHash(): string | undefined { return undefined; }
export function getBundledModelSliceHash(): string | undefined { return undefined; }
export function getModelPricingStatus(): string { return "unknown"; }
export function getEffectiveTokenCost() { return { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }; }
export function hasRecurringTariff(): boolean { return false; }
export function getTimeBasedPricingPeriod(): undefined { return undefined; }
export function getNextTimeBasedPricingTransition(): undefined { return undefined; }
export function calculateUncachedInputCost(): number { return 0; }
export function calculateUsageCost() { return { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }; }
export function calculateCost() { return { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }; }
export function modelsAreEqual(a: any, b: any): boolean {
	return a?.id === b?.id && a?.provider === b?.provider;
}
export function getUpstreamPin(): string | undefined { return undefined; }
export function routedModelsAreEqual(a: any, b: any): boolean {
	return modelsAreEqual(a, b);
}
