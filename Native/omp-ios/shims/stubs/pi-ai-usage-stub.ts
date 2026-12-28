/**
 * Lean stub for `packages/ai/src/usage/**` (provider usage polling) in OmpRuntime-M7.
 * Pure usage calculation helpers in `packages/ai/src/usage.ts` remain real.
 */
export const claudeRankingStrategy = undefined;
export const litellmUsageProvider = undefined;
export const DEFAULT_USAGE_PROVIDERS: readonly unknown[] = [];
export function fetchUsage(): Promise<null> { return Promise.resolve(null); }
export function claudeResetClearedBlockScopes(): unknown[] { return []; }
export function parseClaudeResetCreditsFromUsagePayload(): null { return null; }
export async function listClaudeResetCredits(): Promise<null> { return null; }
export async function consumeClaudeResetCredit(): Promise<Record<string, unknown>> { return { ok: false }; }
export async function listCodexResetCredits(): Promise<null> { return null; }
export function pickSoonestExpiringCredit(): undefined { return undefined; }
export async function consumeCodexResetCredit(): Promise<Record<string, unknown>> { return { ok: false }; }
