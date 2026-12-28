// Lean stubs for desktop-only extensibility modules (legacy-pi-compat, bun-cli, marketplace, skill-descriptions).
export function loadLegacyPiExtension(): Promise<null> { return Promise.resolve(null); }
export function loadLegacyPiModule(): Promise<null> { return Promise.resolve(null); }
export function shareLegacyPiModule(): void {}
export function installLegacyPiSpecifierShim(): void {}
export function createLegacyPiCodingAgentShim(): Record<string, unknown> { return {}; }
export async function runBunCli(): Promise<{ exitCode: number; stdout: string; stderr: string }> {
	return { exitCode: 1, stdout: "", stderr: "bun CLI is unavailable on iPadOS" };
}
export async function resolveBunGitCache(): Promise<null> { return null; }
export async function refreshBunGitCache(): Promise<void> {}

export function getInstalledPluginsRegistryPath(): string { return "/workspace/.omp/agent/plugins/installed.json"; }
export function getMarketplacesCacheDir(): string { return "/workspace/.omp/agent/plugins/marketplaces"; }
export function getMarketplacesRegistryPath(): string { return "/workspace/.omp/agent/plugins/marketplaces.json"; }
export function getPluginsCacheDir(): string { return "/workspace/.omp/agent/plugins/cache"; }
export function parsePluginId(id: string): { name: string; marketplace?: string } { return { name: id }; }
export const DEPENDENCY_INSTALL_ARGS: string[] = [];
export function readDeclaredDependencies(): Record<string, string> { return {}; }
export function assertRuntimePackageName(): void {}
export function readInstalledPluginsRegistry(): Record<string, unknown> { return {}; }
export function scheduleMarketplaceAutoUpdate(): void {}
export type MarketplaceAutoUpdateOptions = Record<string, unknown>;

export class MarketplaceManager {
	async listInstalled(): Promise<unknown[]> { return []; }
	async listMarketplaces(): Promise<unknown[]> { return []; }
	async refresh(): Promise<void> {}
}

export function previewSkillDescription(desc: string): string { return desc; }
export class RoutingHintCatalog {
	list(): unknown[] { return []; }
}
export type RoutingHintCatalogOptions = Record<string, unknown>;
export type RoutingHintRequest = Record<string, unknown>;
export function renderSkillDescriptions(): string { return ""; }
export function createSkillDescriptionCompressor() { return { compress: async (s: string) => s }; }
export function openSessionSkillDescriptionStore(): null { return null; }
export type SkillDescriptionStore = Record<string, unknown>;
export const sharedSkillDescriptionStore = null;
export function getSkillDescription(): undefined { return undefined; }
export function setSkillDescription(): void {}
export function closeSkillDescriptions(): void {}
export function listSkillDescriptions(): Map<string, string> { return new Map(); }
