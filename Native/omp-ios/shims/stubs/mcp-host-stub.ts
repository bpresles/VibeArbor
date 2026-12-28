// Lean stubs for local MCP host process & SQLite MCP cache store.
export const MCP_ERA_RECHECK_MS = 7 * 24 * 60 * 60 * 1_000;
export const MCP_LEGACY_TTL_MS = 30 * 24 * 60 * 60 * 1_000;

export interface McpEraRecord {
	era: string;
	checkedAt: number;
}

export interface McpCacheEntry {
	key: string;
	value: unknown;
	updatedAt: number;
	expiresAt?: number;
}

export function isFresh(_entry: McpCacheEntry, _now = Date.now()): boolean {
	return false;
}

export function cacheParamsKey(params: Record<string, unknown> | undefined): string {
	return JSON.stringify(params ?? {});
}

export class McpStore {
	get(): null { return null; }
	set(): void {}
	delete(): void {}
	close(): void {}
}

export interface LocalMcpHostOptions {
	[key: string]: unknown;
}

export class LocalMcpHost {
	async connectServer(): Promise<never> {
		throw new Error("Local stdio MCP servers are disabled on iPadOS; use remote HTTP/SSE MCP or host bridge");
	}
	async listServers(): Promise<unknown[]> { return []; }
	async disconnectAll(): Promise<void> {}
	async dispose(): Promise<void> {}
}

const singletonHost = new LocalMcpHost();
export function localMcpHost(): LocalMcpHost { return singletonHost; }
export async function disposeLocalMcpHost(): Promise<void> { await singletonHost.dispose(); }
