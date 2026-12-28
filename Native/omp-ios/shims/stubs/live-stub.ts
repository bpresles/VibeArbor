// Lean no-op stub for desktop-only live voice (`coding-agent/src/live/*`, excluding `settings.ts`).
export const LIVE_MODEL = "gpt-live-1.1-codex" as const;
export const STENCIL_LIVE_MODEL = "openai/gpt-live-1.1" as const;
export const STENCIL_VOICE_MODEL = "xai/grok-voice-3.0" as const;

export const LIVE_VOICE_MODELS = {
	[LIVE_MODEL]: {
		provider: "codex",
		label: "GPT-Live 1.1",
		account: "ChatGPT",
		manner: "Speaks and listens at once",
		brand: "openai",
	},
	[STENCIL_LIVE_MODEL]: {
		provider: "stencil",
		label: "GPT-Live 1.1",
		account: "Stencil",
		manner: "Speaks and listens at once",
		brand: "openai",
	},
	[STENCIL_VOICE_MODEL]: {
		provider: "stencil",
		label: "Grok Voice 3.0",
		account: "Stencil",
		manner: "Takes turns",
		brand: "xai",
	},
} as const;

export type LiveVoiceModel = keyof typeof LIVE_VOICE_MODELS;
export const LIVE_VOICE_OPTIONS = [] as const;
export type HostDeviceChoice = { inputDevice?: string; outputDevice?: string };
export type HostAudioDevices = { inputs: unknown[]; outputs: unknown[] };
export type LiveDeviceKind = "input" | "output";
export type LiveRoute = "host" | "remote";
export type LiveTranscript = Record<string, unknown>;
export type LiveSessionControllerOptions = Record<string, unknown>;

export class LiveSessionController {
	dispose(): void {}
	async stop(): Promise<void> {}
}

export class LiveCommandController {
	readonly active = false;
	constructor(..._args: unknown[]) {}
	dispose(): void {}
	async stop(): Promise<void> {}
	async handleCommand(): Promise<void> {}
	async startRemote(): Promise<never> {
		throw new Error("/live realtime voice mode is unavailable on iPadOS.");
	}
}

export async function generateCodexAttestation(): Promise<undefined> {
	return undefined;
}

export async function listHostAudioDevices(): Promise<HostAudioDevices> {
	return { inputs: [], outputs: [] };
}

export async function liveDeviceSettingOptions(): Promise<unknown[]> {
	return [];
}

export function liveModelPickerItems(): unknown[] {
	return [];
}

export function liveDevicePickerItems(): unknown[] {
	return [];
}

export function liveRouteChange(): undefined {
	return undefined;
}

export function remoteAudioEndpoints(): unknown[] {
	return [];
}

export function hasCodexLogin(): boolean {
	return false;
}
