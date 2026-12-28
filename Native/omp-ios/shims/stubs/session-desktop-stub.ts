// Lean stubs for desktop-only session modules (lease-client, foreign stores, project-move, transcript-index, db purge).
export type LeaseRequest = Record<string, unknown>;
export type LeaseReply = { result: boolean | boolean[] | null | undefined } | { error: string };
export type LeaseWorkerInput = Record<string, unknown>;
export type LeaseWorkerEvent = Record<string, unknown>;

export interface LeaseHandle {
	assertHeld(): void;
	release(): void;
}

export interface SessionLeaseReport {
	held: ReadonlySet<string>;
	missing: ReadonlySet<string>;
}

const noopLease: LeaseHandle = {
	assertHeld() {},
	release() {},
};

export function claimLease(): LeaseHandle { return noopLease; }
export function updateSessionOwner(): void {}
export function localLeaseHeld(): boolean { return false; }
export function tryAcquireSessionLease(): LeaseHandle { return noopLease; }
export function probeSessionLeases(): SessionLeaseReport {
	return { held: new Set(), missing: new Set() };
}
export function isSessionLeaseHeld(): boolean | null { return false; }
export async function smokeTestSessionLeaseWorker(): Promise<void> {}

export class CodexSessionStore {
	listSessions(): unknown[] { return []; }
	async readSession(): Promise<null> { return null; }
}

export function defaultAgyAppDataDir(): string { return "/workspace/.gemini/antigravity"; }
export class AgySessionStore {
	listSessions(): unknown[] { return []; }
	async readSession(): Promise<null> { return null; }
}

export interface ProjectMoveOptions {
	[key: string]: unknown;
}
export async function moveProject(): Promise<void> {
	throw new Error("session/project-move is disabled on iPadOS");
}

export type TranscriptRole = "user" | "assistant";
export type TranscriptSyncOutcome = "synced" | "busy" | "unavailable";
export interface TranscriptSyncResult { outcome: TranscriptSyncOutcome; indexed: number; skipped: number; }
export interface TranscriptSyncOptions { [key: string]: unknown; }
export interface TranscriptMatch { path: string; line: number; text: string; }

export function closeTranscriptIndex(): void {}
export function isTranscriptIndexFresh(): boolean { return false; }
export async function syncTranscriptIndex(): Promise<TranscriptSyncResult> {
	return { outcome: "unavailable", indexed: 0, skipped: 0 };
}
export function transcriptSessionIds(): Set<string> { return new Set(); }
export function indexedSessionFiles(): string[] { return []; }
export function fillIndexedSessionCwds(): void {}
export function indexedMessageCounts(): Map<string, number> { return new Map(); }
export function transcriptMatches(): TranscriptMatch[] { return []; }

export function sqliteNumber(value: number | bigint | null | undefined): number {
	return typeof value === "bigint" ? Number(value) : (value ?? 0);
}
export function tableExists(): boolean { return false; }
export function tableHasColumn(): boolean { return false; }
export function sessionArtifactsPath(sessionPath: string): string {
	return sessionPath.replace(/\.jsonl$/, "");
}
export function deleteHistoryRowsForSessions(): void {}
export interface PurgeDeletedSessionRowsOptions { [key: string]: unknown; }
export function purgeDeletedSessionRows(): void {}
