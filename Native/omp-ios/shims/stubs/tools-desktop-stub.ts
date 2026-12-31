// Lean stubs for desktop-only tools (browser, computer, run-code, approval/github caches, pdf/sqlite readers, issue reporter).
export class BrowserTool {}
export class ComputerTool {}
export class ComputerSupervisor {}
export function isComputerAvailable(): boolean { return false; }
export function createBrowserTool(): null { return null; }
export function createComputerTool(): null { return null; }
export function createRunCodeTool(): null { return null; }
export function createReportToolIssueTool(): null { return null; }
export const reportToolIssueTool = null;

// tools/approval-cache
export interface ApprovalGrantStore {
	present(keys: Iterable<string>): ReadonlySet<string>;
	record(key: string, toolName: string, tier?: string): void;
	clear(): void;
}
export type ApprovalGrants = ApprovalGrantStore;

const approvalStores = new Map<string, Set<string>>();

function getOrCreateApprovalBucket(agentDir = "", sessionId?: string): Set<string> {
	if (sessionId === undefined) {
		return new Set<string>();
	}
	const bucketKey = `${agentDir}\0${sessionId}`;
	let bucket = approvalStores.get(bucketKey);
	if (!bucket) {
		bucket = new Set<string>();
		approvalStores.set(bucketKey, bucket);
	}
	return bucket;
}

export function getApprovalGrants(agentDir?: string, sessionId?: string): ApprovalGrantStore {
	const bucket = getOrCreateApprovalBucket(agentDir, sessionId);
	return {
		present(keys: Iterable<string>): ReadonlySet<string> {
			const matched = new Set<string>();
			for (const key of keys) {
				if (bucket.has(key)) matched.add(key);
			}
			return matched;
		},
		record(key: string, _toolName: string, _tier?: string): void {
			bucket.add(key);
		},
		clear(): void {
			bucket.clear();
		},
	};
}
export function approvalDirectoryKey(p: string): string {
	const key = approvalCacheKeyForPath(p);
	if (!key) return "";
	return key.endsWith("/") ? key : `${key}/`;
}
export function approvalCacheKeyForPath(p: string): string { return p; }
export function approvalGrantKey(capability: string, subject?: string): string {
	return subject !== undefined ? `${capability}\0${subject}` : capability;
}
export function clearApprovalGrants(agentDir?: string): void {
	if (agentDir === undefined) {
		approvalStores.clear();
		return;
	}
	const prefix = `${agentDir}\0`;
	for (const key of approvalStores.keys()) {
		if (key.startsWith(prefix)) approvalStores.delete(key);
	}
}

// tools/github-cache
export async function getOrFetchView(): Promise<null> { return null; }
export function getRetainedGeneration(): number { return 0; }
export function retainCachedGeneration(): number { return 0; }
export function resolveGithubCacheAuthKey(): string { return ""; }
export function resolveGitlabCacheAuthKey(): string { return ""; }
export function invalidateAllForNumber(): void {}
export function invalidateAllForRepo(): void {}
export function invalidatePullRequestsForRepo(): void {}
export const GITLAB_TOKEN_ENV_VARS = ["GITLAB_TOKEN", "GLAB_TOKEN"];
export function getGlabConfigPath(): string { return "/workspace/.config/glab-cli/config.yml"; }
export function getForgeIndexFreshnessSync(): null { return null; }
export function readForgeIndexSync(): unknown[] { return []; }
export function upsertForgeIndex(): void {}
export function formatFreshnessNote(): string { return ""; }
export type FreshResult<T = unknown> = { data: T; status: string };
export type CacheStatus = "fresh" | "stale" | "miss";
export interface ForgeIndexEntry { [key: string]: unknown; }

// tools/read-pdf
export type PdfImageReadTarget = { path: string; page?: number };
export type PdfPageReadOptions = Record<string, unknown>;
export async function renderPdfPageScreenshot(): Promise<never> {
	throw new Error("tools/read-pdf is disabled on iPadOS");
}
export function splitPdfImageReadPath(): null { return null; }

// tools/read-sqlite & tools/sqlite-reader
export async function readSqlite(): Promise<never> {
	throw new Error("tools/read-sqlite is disabled on iPadOS");
}
export function resolveSqliteReadPath(): null { return null; }
export function headTruncatedResult(): string { return ""; }
export class SqliteReader { close(): void {} }
export function isSqliteFile(): boolean { return false; }
export function parseSqlitePathCandidates(): string[] { return []; }
export function deleteRowByKey(): never { throw new Error("tools/sqlite-reader is disabled on iPadOS"); }
export function deleteRowByRowId(): never { throw new Error("tools/sqlite-reader is disabled on iPadOS"); }
export function insertRow(): never { throw new Error("tools/sqlite-reader is disabled on iPadOS"); }
export function resolveTableRowLookup(): null { return null; }
export function updateRowByKey(): never { throw new Error("tools/sqlite-reader is disabled on iPadOS"); }
export function updateRowByRowId(): never { throw new Error("tools/sqlite-reader is disabled on iPadOS"); }
export function listTables(): string[] { return []; }
export function looksLikeSqlite(): boolean { return false; }
export function renderTableList(): string { return ""; }

// tools/report-tool-issue
export function createReportIssueTool(): null { return null; }
export function isAutoQaEnabled(): boolean { return false; }
export function setAutoQaConsentHandler(): void {}
export async function flushGrievances(): Promise<void> {}
export function openAutoQaDb(): null { return null; }
export type AutoQaGrievance = Record<string, unknown>;

// tools/browser/*
export async function applyBrowserModeChange(): Promise<void> {}
export function createBrowserPrelude(): null { return null; }
export async function createOwnedProfile(): Promise<never> { throw new Error("tools/browser is disabled on iPadOS"); }
export const DISABLE_AUTOMATION_CONTROLLED_ARG = "";
export async function ensureSignInChromiumExecutable(): Promise<never> { throw new Error("tools/browser is disabled on iPadOS"); }
export async function loadPuppeteer(): Promise<never> { throw new Error("puppeteer-core is disabled on iPadOS"); }
export async function removeUserDataDir(): Promise<void> {}
export const stealthIgnoreDefaultArgs: string[] = [];
export async function gracefulKillTreeOnce(): Promise<void> {}
export async function capturePage(): Promise<never> { throw new Error("tools/browser is disabled on iPadOS"); }
export function isSharedBrowserUnit(): boolean { return false; }
export async function restartSharedBrowser(): Promise<void> {}
export function armIdleCloseForOwner(): void {}
export function cancelIdleCloseForOwner(): void {}
export function demotePersistTabsForOwner(): void {}
export async function freezeTabsForOwner(): Promise<void> {}
export async function releaseIdleTabsForOwner(): Promise<void> {}
export async function releaseTabsForOwner(): Promise<void> {}
export function claimTerminal(): void {}
export function resolveTernPane(): null { return null; }
export type TernPane = Record<string, unknown>;
export async function openTernPage(): Promise<never> { throw new Error("tools/browser/tern is disabled on iPadOS"); }
export type TernPage = Record<string, unknown>;
export class TernError extends Error {}
export type TernErrorKind = string;
export type TernForked = Record<string, unknown>;
export class TernSocketClient { close(): void {} }
export async function installRelayInChrome(): Promise<void> {}
export function resolveChromeInstallTarget(): null { return null; }
export function browserRunsWith(): boolean { return false; }
export function findUnpackedInstalls(): unknown[] { return []; }
export function readUnpackedInstall(): null { return null; }
export function relayBrowserName(): string { return ""; }
export function relayChromiumBrowser(): null { return null; }
export async function startBrowser(): Promise<void> {}
export async function stopBrowser(): Promise<void> {}
export function defaultRelayExtensionDir(): string { return ""; }
export function extensionIdForPath(): string { return ""; }
export async function installRelayExtension(): Promise<void> {}
export function registeredRelayExtensionIds(): string[] { return []; }
export async function syncRelayInstalls(): Promise<void> {}
export async function syncRelayInstallsOnStartup(): Promise<void> {}
export async function runNativeHost(): Promise<void> {}
export async function registerRelayNativeHost(): Promise<void> {}

// tools/computer/*
export async function releaseComputerSessionsForOwner(): Promise<void> {}
export function beginComputerTurnForOwner(): void {}
export function endComputerTurnForOwner(): void {}
export function resumeComputerTurnForOwner(): void {}
export function resumeComputerUseForOwner(): void {}
export function revokeComputerControlForOwner(): void {}
