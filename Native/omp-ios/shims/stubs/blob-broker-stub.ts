// Lean no-op stub for desktop-only blob-broker (`coding-agent/src/blob-broker/*`, excluding `settings.ts`).
export type BlobDestinationId = "provider-files" | "tailscale" | "cloudflared" | "litterbox";

export interface BlobDestinationMetadata<Id extends string = BlobDestinationId> {
	readonly id: Id;
	readonly label: string;
	readonly family: string;
	readonly directImage?: boolean;
	readonly status?: string;
	readonly reason?: string;
}

export const BUILTIN_BLOB_DESTINATIONS: Readonly<Record<BlobDestinationId, BlobDestinationMetadata>> = {
	"provider-files": { id: "provider-files", label: "Provider Files", family: "provider", directImage: true, status: "ready" },
	tailscale: { id: "tailscale", label: "Tailscale Funnel", family: "tunnel", directImage: false, status: "incompatible", reason: "Unavailable on iPadOS" },
	cloudflared: { id: "cloudflared", label: "Cloudflare Tunnel", family: "tunnel", directImage: false, status: "incompatible", reason: "Unavailable on iPadOS" },
	litterbox: { id: "litterbox", label: "Litterbox", family: "ephemeral", directImage: false, status: "incompatible", reason: "Unavailable on iPadOS" },
};

export type BlobBrokerPurgeResponse = Record<string, unknown>;
export type BlobBrokerStatus = Record<string, unknown>;
export type BlobBrokerWorkerConfig = Record<string, unknown>;
export type BlobBrokerSavingsStatus = Record<string, unknown>;
export type ProviderFileCacheEntry = Record<string, unknown>;
export type ProviderFileCacheStatus = Record<string, unknown>;
export type ProviderFileClient = Record<string, unknown>;
export type ProviderFileProvider = string;
export type SnapcompactFrameSink = {
	readonly generation?: number;
	framesFor(text: string, shape: unknown, maxFrames?: number): Promise<unknown[] | undefined>;
};

export function supportsRemoteImageUrls(): boolean {
	return false;
}

export function resolveProviderFileCredential(): undefined {
	return undefined;
}

export function wrapStreamFnWithBlobUrlFallback<T>(streamFn: T): T {
	return streamFn;
}

export class LiveImageUrlService implements SnapcompactFrameSink {
	readonly current = undefined;
	readonly generation = 0;

	constructor(..._args: unknown[]) {}

	async decorateContext<T>(context: T): Promise<T> {
		return context;
	}

	async framesFor(): Promise<undefined> {
		return undefined;
	}

	dispose(): void {}
}

export class ProviderFileCache {}
export function hashProviderFileCredential(): string { return ""; }
export function parsePersistedProviderFileEntry(): null { return null; }
export function createAnthropicFileClient(): null { return null; }
export function createGeminiProviderFileClient(): null { return null; }
export function createOpenAIFileClient(): null { return null; }
export function blobBrokerSavingsJournalPath(): string { return ""; }
export async function readBlobBrokerSavingsStatus(): Promise<null> { return null; }
export function providerFileCachePath(): string { return ""; }
export async function queryBlobBrokerDoctor(): Promise<null> { return null; }
export async function queryBlobBrokerProbe(): Promise<null> { return null; }
export async function queryBlobBrokerPurge(): Promise<Record<string, unknown>> { return {}; }
export async function queryBlobBrokerStatus(): Promise<Record<string, unknown>> { return {}; }
export function resolveBlobBrokerConfigs(): unknown[] { return []; }
export function createConfiguredUploader(): null { return null; }
export function isServeKind(): boolean { return false; }
export class LocalBlobBackend {}
export const MAX_LAZY_RENDER_MS = 0;
export function redactUrl(url: string): string { return url; }
