/**
 * Lean in-memory/no-op stub for `packages/ai/src/auth/**`, `auth-broker/**`, `auth-gateway/**`, and `auth-storage.ts`.
 * Raw API keys never enter the WKWebView JS heap on iPadOS (Keychain lives strictly in Swift).
 */

export const OAUTH_ORG_POLICY_BLOCK_SCOPE = "org-policy";
export const DEFAULT_USAGE_RESERVE_PCT = 0;
export const REMOTE_REFRESH_SENTINEL = "__remote_refresh__";
export const DEFAULT_AUTH_BROKER_BIND = "127.0.0.1:0";
export const DEFAULT_AUTH_GATEWAY_BIND = "127.0.0.1:0";

export class CredentialRekeyError extends Error {}
export class AuthBrokerStartupError extends Error {}

export function oauthAccountKey(provider: string, accountId?: string): string {
	return accountId ? `${provider}:${accountId}` : provider;
}
export function isSameOAuthAccount(): boolean { return false; }
export function matchesReplacementCredential(): boolean { return false; }
export function resolveCredentialIdentityKey(cred?: { provider?: string; accountId?: string }): string {
	return cred?.provider ? oauthAccountKey(cred.provider, cred.accountId) : "";
}
export function matchesUsageAccount(): boolean { return false; }
export function credentialVaultAvailable(): boolean { return false; }
export function loadCredentialCipher(): null { return null; }
export function readCredentialMasterKey(): undefined { return undefined; }

export function getAuthBrokerTokenFilePath(): string { return "/workspace/.omp/auth-broker-token"; }
export function loadAuthAccountPolicyConfig(): Record<string, unknown> { return {}; }
export function readPersistedAuthSettings(): Record<string, unknown> { return {}; }
export function resolveAuthBrokerConfig(): null { return null; }
export async function discoverAuthStorageWithConfig(): Promise<AuthStorage> { return new AuthStorage(); }
export async function openAuthCredentialStore(): Promise<SqliteAuthCredentialStore> { return new SqliteAuthCredentialStore(); }
export async function openLocalAuthCredentialStore(): Promise<SqliteAuthCredentialStore> { return new SqliteAuthCredentialStore(); }
export async function startAuthBroker(): Promise<never> { throw new Error("AuthBroker server is disabled on iPadOS."); }
export function createAuthGatewayRouter(): never { throw new Error("AuthGateway is disabled on iPadOS."); }
export function parseAuthGatewayClients(): unknown[] { return []; }
export async function serveAuthGatewayStdio(): Promise<void> {}
export async function startAuthGateway(): Promise<never> { throw new Error("AuthGateway is disabled on iPadOS."); }

export class AuthBrokerClient {
	async close(): Promise<void> {}
}

export class SqliteAuthCredentialStore {
	static async open(): Promise<SqliteAuthCredentialStore> { return new SqliteAuthCredentialStore(); }
	list(): unknown[] { return []; }
	get(): undefined { return undefined; }
	set(): void {}
	delete(): void {}
	close(): void {}
}

export class AuthStorage {
	#overrides = new Map<string, string>();
	#listeners = new Set<() => void>();

	readonly credentials = {
		list: () => [] as unknown[],
		get: () => undefined,
		reload: async () => {},
		onChange: (fn: () => void) => {
			this.#listeners.add(fn);
			return () => this.#listeners.delete(fn);
		},
		onGeneration: () => () => {},
		onDisabled: () => () => {},
		snapshot: () => ({ credentials: [] }),
	};

	readonly keys = {
		get: async (provider: string) => this.#overrides.get(provider),
		peek: (provider: string) => this.#overrides.get(provider),
		set: async (provider: string, key: string) => { this.#overrides.set(provider, key); },
		delete: async (provider: string) => { this.#overrides.delete(provider); },
		source: (provider: string) => (this.#overrides.has(provider) ? "override" : undefined),
		has: (provider: string) => this.#overrides.has(provider),
		setRuntimeOverride: (provider: string, key: string) => { this.#overrides.set(provider, key); },
		clearRuntimeOverride: (provider: string) => { this.#overrides.delete(provider); },
	};

	readonly oauth = {
		list: () => [] as unknown[],
		login: async () => { throw new Error("OAuth login is handled natively on iPadOS."); },
		logout: async () => {},
		access: async () => undefined,
	};

	readonly sessions = {
		restrict: () => {},
		pin: () => {},
		clear: () => {},
	};

	readonly usage = {
		providerFor: () => undefined,
		report: async () => null,
		ingestHeaders: () => {},
	};

	readonly health = {
		check: async () => ({}),
		status: () => "unknown",
	};

	readonly limits = {
		mark: () => {},
		clear: () => {},
	};

	readonly resets = {
		list: () => [] as unknown[],
	};

	readonly blocks = {
		list: () => [] as unknown[],
	};

	static async create(_dbPath?: string, _options?: unknown): Promise<AuthStorage> {
		return new AuthStorage();
	}

	setAccountPolicies(): void {}
	async replaceStore(): Promise<void> {}
	close(): void {}
	async getApiKey(provider: string): Promise<string | undefined> {
		return this.#overrides.get(provider);
	}
	async reload(): Promise<void> {}
}
