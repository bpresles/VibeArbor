// Lean stubs for desktop-only utils (ttyid, video, video-read, shell-snapshot, forge-cli).
export function getTtyPath(): string | null { return null; }
export function getTerminalId(): string | null { return null; }

export function videoMimeForPath(): string | undefined { return undefined; }
export type VideoSelector = Record<string, unknown>;
export interface MediaRange { start?: number; end?: number; }
export function parseVideoSelector(): VideoSelector | null { return null; }
export function parseTranscriptSelector(): { range?: MediaRange } | null { return null; }
export function parseMediaRange(): MediaRange | null { return null; }
export function rangeInputArgs(): string[] { return []; }
export function parseVideoTimestamp(): number | null { return null; }
export function splitVideoReadTarget(): { path: string; sel: string } | null { return null; }
export interface VideoMetadata { duration: number; width: number; height: number; }
export class VideoError extends Error {}
export function findMediaBinary(): string | undefined { return undefined; }
export function requireMediaBinary(name: string): never { throw new VideoError(`${name} is unavailable on iPadOS`); }
export function parseFrameRate(): number | undefined { return undefined; }
export async function probeVideo(): Promise<never> { throw new VideoError("Video probing is unavailable on iPadOS"); }
export async function waitForMediaProcess(): Promise<void> {}
export function formatDurationLong(totalSeconds: number): string { return `${Math.round(totalSeconds)}s`; }
export function formatVideoDetails(): string { return ""; }
export function formatByteSize(bytes: number): string { return `${bytes} B`; }
export interface VideoPng { data: Uint8Array; width: number; height: number; }
export async function runFfmpeg(): Promise<never> { throw new VideoError("ffmpeg is unavailable on iPadOS"); }
export function isInlineVideoMime(): boolean { return false; }
export async function writeMp4(): Promise<never> { throw new VideoError("mp4 encoding is unavailable on iPadOS"); }
export async function extractVideoFramePng(): Promise<never> { throw new VideoError("video frame extraction is unavailable on iPadOS"); }
export async function decodeStillImageJpeg(): Promise<never> { throw new VideoError("still decoding is unavailable on iPadOS"); }
export interface ContactSheet { png: Uint8Array; }
export async function buildVideoContactSheetPng(): Promise<never> { throw new VideoError("contact sheet is unavailable on iPadOS"); }
export interface ChangedFrameContactSheetOptions { [key: string]: unknown; }
export interface ChangedFrameContactSheet { png: Uint8Array; }
export function formatMediaTimestamp(seconds: number): string { return `${seconds.toFixed(1)}s`; }
export async function buildChangedFrameContactSheetPng(): Promise<never> { throw new VideoError("contact sheet is unavailable on iPadOS"); }

export const MAX_VIDEO_INLINE_BYTES = 512 * 1024 * 1024 - 1;
export const MAX_VIDEO_FRAMES = 16_384;
export const MAX_VIDEO_JPEG_BYTES = 50 * 1024 * 1024;
export const MAX_VIDEO_AUDIO_URL_BYTES = 50 * 1024 * 1024;
export const VIDEO_READ_AUDIO_RATE = 24_000;
export async function probeVideoReadMetadata(): Promise<never> { throw new VideoError("video-read is unavailable on iPadOS"); }
export interface VideoReadSegmentRequest { [key: string]: unknown; }
export interface VideoReadExecutionOptions { [key: string]: unknown; }
export async function executeVideoRead(): Promise<never> { throw new VideoError("video-read is unavailable on iPadOS"); }

export async function getOrCreateSnapshot(): Promise<null> { return null; }

export class CwdLookupMemo<T = unknown> {
	readonly #loader?: (cwd: string, signal?: AbortSignal) => Promise<T>;
	readonly #cache = new Map<string, Promise<T>>();
	constructor(loader?: (cwd: string, signal?: AbortSignal) => Promise<T>) {
		this.#loader = loader;
	}
	get(cwd: string, signal?: AbortSignal): Promise<T> {
		if (!this.#loader) return Promise.reject(new Error("CwdLookupMemo unavailable"));
		let cached = this.#cache.get(cwd);
		if (!cached) {
			cached = this.#loader(cwd, signal).catch(err => {
				this.#cache.delete(cwd);
				throw err;
			});
			this.#cache.set(cwd, cached);
		}
		return cached;
	}
	set(cwd: string, value: Promise<T>): void {
		this.#cache.set(cwd, value);
	}
	invalidate(cwd?: string): void {
		if (cwd === undefined) this.#cache.clear();
		else this.#cache.delete(cwd);
	}
}
export interface ForgeCliResult { exitCode: number; stdout: string; stderr: string; }
export interface ForgeCliSpec { [key: string]: unknown; }
export type ForgeFailureCode = "no_repository" | "cli_missing" | "signed_out";
export class ForgeCliError extends Error {
	constructor(message: string, readonly code: ForgeFailureCode) {
		super(message);
		this.name = "ForgeCliError";
	}
}
export const FORGE_NON_INTERACTIVE_ENV: Record<string, string | undefined> = {};
export async function runForgeCli(): Promise<ForgeCliResult> {
	return { exitCode: 1, stdout: "", stderr: "forge CLI is unavailable on iPadOS" };
}
