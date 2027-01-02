// Lean no-op / graceful-error stubs for desktop-only domains.

// ── eval/* ──
export const EVAL_STATE_CONTEXT_TYPE = "eval-state";
export function formatEvalStateContext(): string { return ""; }
export function isEvalStateContext(): boolean { return false; }
export function releaseAgentHandles(): void {}
export function releaseCompletionHandles(): void {}
export function releaseJudgmentBatches(): void {}
export const EVAL_TIMEOUT_PAUSE_OP = "pause";
export const EVAL_TIMEOUT_RESUME_OP = "resume";
export class IdleTimeout { reset() {} clear() {} }
export type PreparedEvalSource = { code: string };
export function prepareEvalSource(code: string) { return { code }; }
export class EvalKernelNotRunningError extends Error {}
export function resolveJsKernelIdentity(): string { return "js"; }
export function resolvePythonKernelIdentity(): string { return "py"; }
export function namespaceSessionId(id: string): string { return id; }
export async function invokeJsTool(): Promise<never> { throw new Error("eval/js is disabled on iPadOS"); }
export function disposeVmContextsByOwner(): void {}
export function hasVmContextOwnedBy(): boolean { return false; }
export function isJudgmentBatchProgress(): boolean { return false; }
export const JUDGMENT_BATCH_PROGRESS_EVENT_CHANNEL = "eval:judgment-batch";
export type JudgmentBatchProgress = Record<string, unknown>;
export async function sessionJudge(): Promise<null> { return null; }
export type MentionablePrelude = { name: string; description?: string };
export const MENTIONABLE_PRELUDES: MentionablePrelude[] = [];
export const COMPUTER_PRELUDE = "computer";
export function preludeMentionUrl(name: string): string { return `prelude://${name}`; }
export function mentionedPrelude(): null { return null; }
export async function switchPrelude(): Promise<void> {}
export function evalPreludeSummary(): string { return ""; }
export function getEnabledEvalPreludes(): unknown[] { return []; }
export function hasEvalPreludeGuide(): boolean { return false; }
export function noteEvalPreludesNamed(): void {}
export type EvalPreludeDefinition = Record<string, unknown>;
export async function callPythonTool(): Promise<never> { throw new Error("eval/py is disabled on iPadOS"); }
export function describePythonTools(): string { return ""; }
export async function disposeAllKernelSessions(): Promise<void> {}
export async function disposeKernelSessionsByOwner(): Promise<void> {}
export async function executePython(): Promise<never> { throw new Error("eval/py is disabled on iPadOS"); }
export function livePythonKernelsOwnedBy(): unknown[] { return []; }
export type PythonResult = Record<string, unknown>;
export const PYTHON_KERNEL_CANCEL_BUDGET_MS = 1000;
export function getCachedPythonKernelAvailability(): boolean { return false; }
export async function checkPythonKernelAvailability(): Promise<boolean> { return false; }
export class PythonMemoryGuard {
	start() {}
	stop() {}
	dispose() {}
	async onTurnEnd(): Promise<void> {}
	takeNotice(): null { return null; }
}
export async function ensureManagedVenv(): Promise<never> { throw new Error("eval/py/venv is disabled on iPadOS"); }
export async function stageRunnerScript(): Promise<string> { return ""; }
export function defaultEvalSessionId(): string { return "eval-disabled"; }
export function resolveFirstLaunchPythonEvalWarning(): null { return null; }
export function isEvalBridgeToolCall(): boolean { return false; }
export function isEvalBridgeToolCallable(): boolean { return false; }
export const TOUCH_ID_ENV = "OMP_TOUCH_ID";
export const TOUCH_HOOK_ENV = "PI_TOUCH_HOOK";
export const TOUCH_SOCK_ENV = "OMP_TOUCH_SOCK";
export const TOUCH_SYNC_ENV = "OMP_TOUCH_SYNC";
export function touchHookEnv(): Record<string, string> { return {}; }
export function touchHookDir(): string { return ""; }
export const jsBackend = { available: false };
export const pythonBackend = { available: false };

// ── disasm / ghidra / ida / binja / dap ──
const noopSetting = (id: string) => ({
	id,
	default: undefined,
	get: (): undefined => undefined,
	listen: () => () => {},
	sources: [] as unknown[],
});
export const cfgDisasmBackend = noopSetting("disassembler.backend");
export const DISASM_BACKEND_IDS = [] as const;
export type DisasmBackendId = string;
export function databaseOwner(): null { return null; }
export function isExecutableFile(): boolean { return false; }
export const SLICE_SEPARATOR = ":";
export function installStatus(): Record<string, unknown> { return {}; }
export function releaseDatabases(): void {}
export function resolveWorkerRuntime(): null { return null; }
export async function acquireDatabase(): Promise<never> { throw new Error("disasm is disabled on iPadOS"); }
export async function readBinaryMetadata(): Promise<null> { return null; }
export function createDsmPrelude(): null { return null; }
export function releaseDsmReferences(): void {}
export const DSM_REFERENCES = new Set<string>();
export type DsmReferenceOwner = Record<string, unknown>;
export function ghidraHostSupported(): boolean { return false; }
export const cfgIdaInstall = noopSetting("ida.install");
export const cfgBinjaInstall = noopSetting("binja.install");
export class DapClient { async dispose(): Promise<void> {} }

// ── lsp/* ──
export const writethroughNoop = async () => {};
export type WritethroughCallback = () => Promise<void>;
export function createLspWritethrough() { return writethroughNoop; }
export async function flushLspWritethroughBatch(): Promise<void> {}
export const LSP_BATCH_TOOLS = new Set<string>();
export function getLspBatchRequest(): null { return null; }
export async function notifyWorkspaceWatchedFiles(): Promise<void> {}
export function holdSharedLsp(): () => void { return () => {}; }
export function isSharedLspEnabled(): boolean { return false; }
export function onSharedLspChange(): () => void { return () => {}; }
export class DeferredDiagnostics { clear() {} async flush() { return []; } }
export function getDiagnosticsLedger(): null { return null; }
export async function discoverStartupLspServers(): Promise<unknown[]> { return []; }
export async function warmupLspServers(): Promise<void> {}
export type LspStartupServerInfo = Record<string, unknown>;
export const LSP_STARTUP_EVENT_CHANNEL = "lsp:startup";
export type LspStartupEvent = Record<string, unknown>;
export class LspTool { static createIf(): null { return null; } }
export const FileChangeType = { Created: 1, Changed: 2, Deleted: 3 };
export class LspManager { async dispose() {} getTools() { return []; } }

// ── collab/* ──
export const COLLAB_GUEST_ALLOWED_COMMANDS: Readonly<Record<string, true>> = {};
export const COLLAB_REGISTRY_VERSION = 1;
export class CollabController {
	host: undefined = undefined;
	autoStart(): void {}
	async stop(): Promise<void> {}
	async shutdown(): Promise<void> {}
	dispose(): void {}
}
export class CollabGuestLink {
	readOnly = false;
	hubRemote = undefined;
	async leave(): Promise<void> {}
	close(): void {}
}
export class CollabLinkError extends Error {}
export function listCollabHosts(): Promise<unknown[]> { return Promise.resolve([]); }
export function resolveCollabHostLink(): null { return null; }
export function isCollabGuest(): boolean { return false; }

// ── daemon/* ──
export class DaemonClient { async close(): Promise<void> {} }
export class DaemonTimeoutError extends Error {}
export class DaemonRejectedError extends Error {}
export class DaemonRestartingError extends Error {}
export const daemonClient = null;
export function canonicalProjectDir(p: string): string { return p; }
export function closeDaemonClient(): void {}
export async function probeDaemon(): Promise<boolean> { return false; }
export function registerOnBoard(): () => void { return () => {}; }
export function isSameProcess(): boolean { return false; }
export function processStartTime(): number { return 0; }
export const INFER_CONNECTION_CLOSED = "closed";
export class InferConnection { async close() {} }
export async function smokeTestInferWorker(): Promise<void> {}
export const daemonMutex = { lock: async () => () => {} };
export function installDaemonProviderSlotBroker(): () => void { return () => {}; }
export function decodeMessage(): null { return null; }
export function encodeMessage(): Uint8Array { return new Uint8Array(0); }
export class FrameDecoder {}
export class FrameWriter {}
export const SPEECH_MODULE_KIND = "speech";
export function speechUnitKey(): string { return ""; }
export function speechUnitParams(): Record<string, unknown> { return {}; }
export function claimWorkerStdout(): void {}
export async function syncTranscripts(): Promise<void> {}
export function daemonDir(): string { return "/tmp/omp-daemon"; }
export function unitLogDir(): string { return "/tmp/omp-daemon/logs"; }
export function daemonDbPath(): string { return "/tmp/omp-daemon/daemon.db"; }
export const DAEMON_OUTPUT_PATTERN_FLAGS = "";
export const DAEMON_WORKER_ARG = "--daemon-worker";
export const DAEMON_DIR_ENV = "OMP_DAEMON_DIR";
export const DAEMON_TCP_ENV = "OMP_DAEMON_TCP";
export const GLOBAL_SCOPE = "global";
export function projectScope(p: string): string { return p; }
export function readStoredUnits(): unknown[] { return []; }
export function openDaemonTouch(): null { return null; }

// ── stt / tts ──
export type SttState = "idle" | "starting" | "recording" | "transcribing";
export type SttCallbacks = Record<string, unknown>;
export type DictationTarget = Record<string, unknown>;
export class SttController {
	state: SttState = "idle";
	dispose(): void {}
}
export const STTController = SttController;
export class MicCursor {
	dispose(): void {}
}
export function isDictationAvailable(): boolean { return false; }
export async function downloadSttModel(): Promise<void> {}
export function isSttModelCached(): boolean { return false; }
export const DEFAULT_STT_MODEL_KEY = "";
export const STT_MODELS: unknown[] = [];
export const STT_MODEL_OPTIONS: unknown[] = [];
export function isSttModelKey(): boolean { return false; }
export class TtsController { dispose() {} }
export async function downloadTtsModel(): Promise<void> {}
export function isTtsLocalModelKey(): boolean { return false; }
export function isTtsModelCached(): boolean { return false; }
export const TTS_LOCAL_MODELS: unknown[] = [];
export const sessionShellSpeech = null;
export class SpeakableStream {}
export class SpeechEnhancer {
	constructor(_options?: unknown) {}
}
export class StreamingAudioPlayer { stop() {} }
export const ttsClient = null;
export async function shutdownTtsClient(): Promise<void> {}
export const vocalizer = {
	setModelSource(): void {},
	setEnhancer(): void {},
	enforceProviderPolicy(): void {},
	clear(): void {},
	pushDelta(): void {},
	flush(): void {},
	speak(): void {},
	isSpeaking(): boolean { return false; },
	idle(): boolean { return true; },
	suspend(): () => void { return () => {}; },
	duck(): void {},
	unduck(): void {},
};
export function resolveLocalSpeechModelId(): string { return ""; }
export function encodeWav(): Uint8Array { return new Uint8Array(0); }

// ── mnemopi / hindsight / autoresearch / security / cleanse / commit / judgment / perf / bench / worktree/ovnfs ──
export function projectBankSegment(p: string): string { return p; }
export function truncateApproxTokens(s: string): string { return s; }
export async function shutdownMnemopiEmbedClient(): Promise<void> {}
export const MNEMOPI_EMBED_WORKER_ARG = "--mnemopi-embed";
export const MNEMOPI_NOTICE_SOURCE = "mnemopi";
const mnemopiStateMap = new Map<unknown, unknown>();
export function getMnemopiSessionState(key?: unknown): unknown { return mnemopiStateMap.get(key) ?? null; }
export function setMnemopiSessionState(key: unknown, val: unknown): void { mnemopiStateMap.set(key, val); }
export class MnemopiSessionState {}

export function diffMentalModelContent(): string { return ""; }
export function loadHindsightConfig(): null { return null; }
export function isHindsightConfigured(): boolean { return false; }
export async function reloadMentalModelsForSession(): Promise<void> {}
export function resolveSeedsForScope(): unknown[] { return []; }
export function seedAlreadyExists(): boolean { return false; }
export function summarizeMentalModel(): string { return ""; }
export function memoryBeforeCwdMove(): void {}
export async function rebindMemoryBackendForCwd(): Promise<void> {}
export async function ensureBankExists(): Promise<void> {}
export class HindsightApi {}
export class HindsightError extends Error {}
export function formatCurrentTime(): string { return ""; }
export function formatMemories(): string { return ""; }
export const HINDSIGHT_NOTICE_SOURCE = "hindsight";
export class HindsightSessionState {}

export function createAutoresearchExtension(): null { return null; }
export function parseDirtyPathsWithStatus(): unknown[] { return []; }
export function currentResults(): unknown[] { return []; }
export function formatElapsed(): string { return "0s"; }
export function findBaselineMetric(): undefined { return undefined; }
export function findBaselineResult(): undefined { return undefined; }
export function findBaselineRunNumber(): undefined { return undefined; }
export function findBaselineSecondary(): undefined { return undefined; }
export function isBetter(): boolean { return false; }
export function formatNum(n: number): string { return String(n); }
export function fmtNum(n: number): string { return String(n); }

export async function selectSecurityOAuthAccount(): Promise<null> { return null; }
export class CodexSecurityCloudClient {}
export async function pullCodexSecurityCloudResults(): Promise<unknown[]> { return []; }
export function createSecurityEvidenceId(): string { return "sec-0"; }
export class SecurityStore { close() {} }
export function writeSecurityFileAtomic(): void {}
export async function importCodexSecurityBundle(): Promise<unknown[]> { return []; }
export async function importSarifFile(): Promise<unknown[]> { return []; }
export function createPublicSecurityScan() { return {}; }
export function redactPrivateSecurityMetadata<T>(v: T): T { return v; }
export function createSecurityResource() { return {}; }

export async function runCleanse(): Promise<void> {}
export async function runCleanseCommand(): Promise<void> {}

export async function runAgenticCommit(): Promise<never> { throw new Error("commit/agentic is disabled on iPadOS"); }
export class CommitInferenceCache { close() {} }
export function computeCommitCacheKey(): string { return ""; }

export function hasNativeJudge(): boolean { return false; }
export async function judgeNatively(): Promise<null> { return null; }
export function judgeAnswersBoxes(): unknown[] { return []; }
export function judgeGateOpen(): boolean { return false; }
export function nativeJudgeRejection(): null { return null; }
export function journalJudgmentUsage(): void {}
export function resolveJudge(): null { return null; }
export const sharedJudgmentCache = null;
export function onJudgeRejection(): void {}
export async function openStandaloneJudge(): Promise<null> { return null; }
export class JudgmentCache { close() {} }

export function busyShare(): number { return 0; }
export const FREEZE_MS = 100;
export function stallTime(): number { return 0; }
export function threadBusyShare(): number { return 0; }
export function windowCount(): number { return 0; }
export function emptyPerfReportText(): string { return ""; }
export const PERF_REPORT_USAGE = "";
export function parsePerfReportDays(): number { return 7; }
export function perfSummaryLine(): string { return ""; }
export function readPerfReport(): null { return null; }
export function renderPerfReportMarkdown(): string { return ""; }
export function trackPerfSession(): () => void { return () => {}; }
export function listenForPerfWindows(): void {}
export async function capturePerf(): Promise<void> {}

export async function runExaCommand(): Promise<void> {}
export async function runIfBenchCommand(): Promise<void> {}
export async function runWmBenchCommand(): Promise<void> {}
export const MAX_NAMES = 0;
export async function runSizeBenchCommand(): Promise<void> {}
export const SIZE_BENCH_PROBES: unknown[] = [];

export const ovnfsWorktree = null;
export const OVNFS_RECORD_DIR = ".ovnfs";
export function isOvnfsSupported(): boolean { return false; }
export function releaseOvnfsCheckout(): void {}
export const OVNFS_CHECKOUT_FILE = "checkout.json";
export function checkoutStem(s: string): string { return s; }
export async function newCheckout(): Promise<never> { throw new Error("ovnfs is disabled on iPadOS"); }
export async function removeCheckout(): Promise<void> {}
export async function callOvnfs(): Promise<never> { throw new Error("ovnfs is disabled on iPadOS"); }
export async function callSocket(): Promise<never> { throw new Error("ovnfs is disabled on iPadOS"); }
export class OvnfsError extends Error {}
export function socketFeatures(): string[] { return []; }
export async function runningDaemon(): Promise<null> { return null; }
export async function startDaemon(): Promise<never> { throw new Error("ovnfs is disabled on iPadOS"); }

