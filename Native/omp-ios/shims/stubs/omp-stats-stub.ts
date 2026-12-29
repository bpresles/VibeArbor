// Lean stub for @oh-my-pi/omp-stats & @oh-my-pi/pi-mnemopi (desktop SQLite/native stats & vector memory).
export function buildSessionTraceFromSnapshots() { return null; }
export const COMPRESS_SCRATCH_PREFIX = ".compress-";
export function isCompressScratchPath(): boolean { return false; }
export async function withStatsSyncLock<T>(fn: () => Promise<T> | T): Promise<T> { return fn(); }
export async function startServer(
	port?: number,
): Promise<{ hostname: string; port: number; reused: boolean; stop: () => void; url: string }> {
	const launcher = (
		globalThis as {
			__vibearborLaunchStatsDashboard?: (opts?: { port?: number }) => Promise<{ url: string; port?: number }>;
		}
	).__vibearborLaunchStatsDashboard;
	if (!launcher) {
		throw new Error("omp-stats dashboard launcher is not registered");
	}
	const result = await launcher(typeof port === "number" ? { port } : undefined);
	let hostname = "127.0.0.1";
	let boundPort = result.port ?? (typeof port === "number" ? port : 3847);
	try {
		const parsed = new URL(result.url);
		if (parsed.hostname) hostname = parsed.hostname;
		if (parsed.port) boundPort = Number(parsed.port);
	} catch {
		// Keep fallback host/port if url isn't a full URL
	}
	return {
		hostname,
		port: boundPort,
		reused: true,
		stop: () => {},
		url: result.url,
	};
}
export function formatStatsDashboardUrl(hostname = "127.0.0.1", port = 3847): string {
	const urlHostname = hostname.includes(":") && !hostname.startsWith("[") ? `[${hostname}]` : hostname;
	return `http://${urlHostname}:${port}`;
}
export async function smokeTestSpotlightWorker(): Promise<void> {}
export async function smokeTestSyncWorker(): Promise<void> {}
export async function syncAllSessions(): Promise<void> {}
export function getDailyActivity(): unknown[] { return []; }
export function readDailyActivity(): unknown[] { return []; }
export const STATS_SYNC_WORKER_ARG = "--stats-sync";
export const STATS_SPOTLIGHT_WORKER_ARG = "--stats-spotlight";
export function isFastembedModelCached(): boolean { return false; }
export const defaultLocalModelInitializer = null;
