/**
 * Lean stub for `packages/ai/src/registry/**` and OAuth modules in OmpRuntime-M7.
 * All OAuth / desktop provider discovery is handled natively in Swift; JS sees an empty registry.
 */

export const PROVIDER_REGISTRY: readonly unknown[] = [];
export const PASTE_CODE_LOGIN_PROVIDERS: ReadonlySet<string> = new Set();
export const BROKER_CALLBACK_PORT_ENV = "OMP_OAUTH_CALLBACK_PORT";

export function getProviderDefinition(): undefined { return undefined; }
export function getOAuthProviders(): readonly unknown[] { return []; }
export function getOAuthCredentialProvider(): undefined { return undefined; }
export function isLoginListed(): boolean { return false; }
export async function refreshProviderOAuthToken(): Promise<never> {
	throw new Error("OAuth token refresh is handled natively on iPadOS.");
}
export function registerOAuthProvider(): void {}
export function unregisterOAuthProvider(): void {}
export function unregisterOAuthProviders(): void {}
export function setUnpausedProviders(): void {}
export function assertProviderEnabled(): void {}
export function resolveCallbackPort(): number { return 0; }

export class OAuthCallbackFlow {
	async waitForCode(): Promise<never> {
		throw new Error("Local OAuth callback server is disabled on iPadOS.");
	}
	close(): void {}
}

export function decodeJwtPayload(token: string): Record<string, unknown> | null {
	try {
		const parts = token.split(".");
		if (parts.length < 2) return null;
		const b64 = parts[1].replace(/-/g, "+").replace(/_/g, "/");
		const padded = b64 + "=".repeat((4 - (b64.length % 4)) % 4);
		return JSON.parse(atob(padded)) as Record<string, unknown>;
	} catch {
		return null;
	}
}

export function decodeJwt(token: string): Record<string, unknown> | null {
	return decodeJwtPayload(token);
}

export function jwtExpiryMs(token: string): number | undefined {
	const payload = decodeJwtPayload(token);
	const exp = payload?.exp;
	return typeof exp === "number" ? exp * 1000 : undefined;
}
