// Lean stub for @oh-my-pi/omp-stats & @oh-my-pi/pi-mnemopi (desktop SQLite/native stats & vector memory).
export function buildSessionTraceFromSnapshots() { return null; }
export const COMPRESS_SCRATCH_PREFIX = ".compress-";
export function isCompressScratchPath(): boolean { return false; }
export async function withStatsSyncLock<T>(fn: () => Promise<T> | T): Promise<T> { return fn(); }
export async function startServer(): Promise<never> { throw new Error("omp-stats server is disabled on iPadOS"); }
export function formatStatsDashboardUrl(): string { return ""; }
export async function smokeTestSpotlightWorker(): Promise<void> {}
export async function smokeTestSyncWorker(): Promise<void> {}
export async function syncAllSessions(): Promise<void> {}
export function getDailyActivity(): unknown[] { return []; }
export function readDailyActivity(): unknown[] { return []; }
export const STATS_SYNC_WORKER_ARG = "--stats-sync";
export const STATS_SPOTLIGHT_WORKER_ARG = "--stats-spotlight";
export function isFastembedModelCached(): boolean { return false; }
export const defaultLocalModelInitializer = null;
