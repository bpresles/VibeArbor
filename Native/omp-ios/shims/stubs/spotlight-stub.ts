// Lean no-op stub for desktop-only spotlight (`coding-agent/src/spotlight/*`, excluding `settings.ts`).
export const ALL_TOOLS = "*";
export const SPOTLIGHT_FULL_OUTPUT_MAX_BYTES = 4 * 1024 * 1024;
export const SPOTLIGHT_ENTRY = "spotlight";
export const SELF_SHAPED_TOOLS: Readonly<Record<string, true>> = { read: true, bash: true, eval: true };
export const SHAPE_RULE = "";
export const SHORT_CHARS = 0;
export const NO_CREDENTIAL_NOTICE = "";
export const SPOTLIGHT_INTENT_DESCRIPTION = "";
export const SPOTLIGHT_INTENT_GUIDANCE = "";
export const SPOTLIGHT_NOTICE_SOURCE = "spotlight";

export type SpotlightThinking = "low" | "med" | "high" | "max";
export type SpotlightSession = Record<string, unknown>;
export type SpotlightRequest = Record<string, unknown>;
export type SpotlightReply = Record<string, unknown>;
export type CalledToolShaper = (call: unknown) => Promise<unknown>;
export type ShapeInput = Record<string, unknown>;
export type ShapePart<T = unknown> = { result: T; request: Record<string, unknown> };
export interface CallContext {
	task: string;
	said: string;
	intent: string;
	commands: string[];
	source: string;
}

export class SpotlightError extends Error {}

export class SpotlightClient {
	onCredentialMissing?: () => void;
	onAccessDenied?: (reason: string) => void;
	async probeAccess(): Promise<void> {}
	close(): void {}
}

export class RecordingScorer {
	params: unknown = undefined;
}

export function shapesItself(tool: string): boolean {
	return Object.hasOwn(SELF_SHAPED_TOOLS, tool);
}

export function spotlightSessionAccess(): "unavailable" {
	return "unavailable";
}

export function spotlightAllowed(): boolean {
	return false;
}

export function createSpotlightClient(): SpotlightClient {
	return new SpotlightClient();
}

export function forgetSpotlightDenial(): void {}

export function startSpotlightExperiment(): undefined {
	return undefined;
}

export function shapingExperiment(): undefined {
	return undefined;
}

export function nativeShapingOff(): boolean {
	return true;
}

export function shapesOutput(): boolean {
	return false;
}

export function accessDeniedNotice(reason?: string): string {
	return reason ?? "";
}

export function buildCallContext(): CallContext {
	return { task: "", said: "", intent: "", commands: [], source: "" };
}

export function callSummary(): string {
	return "";
}

export function journalShape(): void {}
export function countTokens(): number { return 0; }
export function noteCall(): void {}
export function noteShown(): void {}
export function syncSeen(): void {}
export function words(): string[] { return []; }
export function shapeProbeFor(): undefined { return undefined; }
export function scorableLines(): string[] { return []; }

export async function shapeCalledTool(): Promise<undefined> {
	return undefined;
}

export async function shapeToolText(): Promise<undefined> {
	return undefined;
}

export async function shapeToolResult<T>(
	_session: unknown,
	_toolCallId: string,
	_request: unknown,
	inner: T,
): Promise<T> {
	return inner;
}

export async function shapeToolParts<T>(
	_session: unknown,
	_toolCallId: string,
	_meta: unknown,
	_layout: unknown,
	parts: ReadonlyArray<ShapePart<T>>,
): Promise<{ results: T[]; spotlight: undefined }> {
	return { results: parts.map(part => part.result), spotlight: undefined };
}

export async function readArtifactText(): Promise<null> {
	return null;
}

export async function standaloneFindSpotlight(): Promise<null> {
	return null;
}

export const SpotlightSheet = () => null;
export function spotlightOverlay(): Record<string, unknown> { return {}; }
export const SpotlightNotice = () => null;
