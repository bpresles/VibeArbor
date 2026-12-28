// Lean stubs for desktop-only CLI commands & supervisors.
export function requestRestart(): never { throw new Error("cli/restart-supervisor is unavailable on iPadOS"); }
export function requestSupervisedRestart(): never { throw new Error("cli/restart-supervisor is unavailable on iPadOS"); }
export function attachRestartSupervisor(): void {}
export async function superviseRestarts(): Promise<void> {}
export function restartLauncherArgv0(): string { return "omp"; }
export function isRestartSupported(): boolean { return false; }

export function collectGcErrors(): string[] { return []; }
export async function runGcCli(): Promise<void> {}
export async function runGcCommand(): Promise<void> {}
export type GcCommandArgs = Record<string, unknown>;

export async function runRenderCli(): Promise<void> {}
export async function runRenderCommand(): Promise<void> {}

export function canSelfUpdate(): boolean { return false; }
export async function runUpdateCli(): Promise<void> {}
export async function runUpdateCommand(): Promise<void> {}
export async function syncRelayAfterVerifiedUpdate(): Promise<void> {}
export async function verifyInstalledVersion(): Promise<boolean> { return false; }
export type UpdateOutcome = Record<string, unknown>;
export type UpdateProgress = Record<string, unknown>;

export async function showGitOverlay(): Promise<void> {}
export async function runGitTui(): Promise<void> {}
export const DIFF_CONTEXT_LINES = 3;
export function buildLineSelectionPatch(): string { return ""; }

export async function addWorktree(): Promise<void> {}
export async function clearWorktrees(): Promise<void> {}
export async function listWorktrees(): Promise<unknown[]> { return []; }
export async function runWorktreeCli(): Promise<void> {}

export const SKILL_ACTIONS: string[] = [];
export const SKILL_USAGE = "";
export type SkillAction = string;
export async function runSkillCli(): Promise<void> {}
export async function runSkillCommand(): Promise<void> {}

export function formatLoginIdentity(): string { return ""; }
export function loginFollowUps(): unknown[] { return []; }
export async function pickIndex(): Promise<number> { return -1; }
export async function pickOAuthProvider(): Promise<null> { return null; }
export async function runTerminalOAuthLogin(): Promise<void> {}
export async function runOAuthTerminal(): Promise<void> {}
export async function runLoginCli(): Promise<void> {}
export async function runLoginCommand(): Promise<void> {}
export async function runShellCli(): Promise<void> {}
export async function runShellCommand(): Promise<void> {}
export type ShellCommandArgs = Record<string, unknown>;
export async function runClaudeTraceCli(): Promise<void> {}
