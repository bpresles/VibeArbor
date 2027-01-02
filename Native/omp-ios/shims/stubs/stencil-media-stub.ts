// Lean no-op stub for Stencil Cloud / media tools (disabled on iPadOS).

export type StencilAuthPeek =
	| { status: "present"; token?: string }
	| { status: "unknown" }
	| { status: "missing" };

export function peekStencilAuth(): StencilAuthPeek {
	return { status: "missing" };
}

export class StencilCredential {
	constructor(_authStorage?: unknown) {}

	async resolve(): Promise<null> {
		return null;
	}

	static get missingMessage(): string {
		return "External hosted media is unavailable on iPadOS.";
	}

	close(): void {}
}

export function ternStencilTokenState() {
	return { state: "absent" as const };
}

export async function ternStencilToken(): Promise<null> {
	return null;
}

export const MEDIA_KINDS = ["image", "video", "audio", "tts", "3d", "stt"] as const;
export type MediaKind = (typeof MEDIA_KINDS)[number];

export function knownMediaKinds(): readonly MediaKind[] {
	return [];
}

export async function refreshMediaKinds(): Promise<void> {}

export interface MediaAvailability {
	readonly image: "default" | "explicit" | undefined;
	readonly speechTts: readonly string[];
	readonly speechStt: readonly string[];
	readonly openrouterVideo: boolean;
	readonly kinds: readonly MediaKind[];
}

export function mediaAvailability(): MediaAvailability {
	return {
		image: undefined,
		speechTts: [],
		speechStt: [],
		openrouterVideo: false,
		kinds: [],
	};
}

export function createMediaPrelude() {
	return { name: "media", id: "media", enabled: () => false };
}
