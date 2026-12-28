// Lean stub for desktop web search providers, browser scraping, and Node HTTP session.
export class SearchProvider {
	readonly id: string = "disabled";
	readonly label: string = "Disabled";
	isAvailable(): Promise<boolean> { return Promise.resolve(false); }
	search(): Promise<never> { return Promise.reject(new Error("Web search providers are disabled on iPadOS")); }
}

export interface SearchParams {
	query: string;
	numResults?: number;
	[key: string]: unknown;
}

export interface SearchProviderFailure {
	provider: string;
	error: string;
}

export function formatSearchProviderFailure(error: unknown, provider: { id: string; label: string }): string {
	return `${provider.label} (${provider.id}): ${error instanceof Error ? error.message : String(error)}`;
}

export function formatSearchProviderFailures(failures: readonly SearchProviderFailure[]): string {
	return failures.map(f => `${f.provider}: ${f.error}`).join("; ");
}

export function isRegisteredSearchEngine(_id: string): boolean { return false; }

export async function getSearchProvider(_id: string): Promise<SearchProvider> {
	throw new Error("Web search providers are disabled on iPadOS");
}

export async function getGroundedSearchProvider(_grounding: unknown): Promise<SearchProvider> {
	throw new Error("Grounded web search is disabled on iPadOS");
}

export function findCredential(): Promise<null> { return Promise.resolve(null); }
export function xaiModelChain(): string[] { return []; }
export function rankXAIProviders(): string[] { return []; }
export function targetsX(): boolean { return false; }
export function xSearchAvailable(): boolean { return false; }
export function getAvailableAuthMethods(): string[] { return []; }

export interface LoadedHtmlPage {
	url: string;
	html: string;
	text?: string;
}

export interface BrowseHooks {}

export async function browse(): Promise<never> {
	throw new Error("web/browse is disabled on iPadOS");
}

export class HttpSession {
	async close(): Promise<void> {}
	async fetch(): Promise<never> {
		throw new Error("web/http-session is disabled on iPadOS");
	}
}
