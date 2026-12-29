import { isWasmLoaded, visibleWidth } from "@oh-my-pi/pi-natives/browser";
import type { Model } from "@oh-my-pi/pi-ai";
import type { Settings } from "@oh-my-pi/pi-coding-agent/config/settings";
import type { ExtensionSessionModes } from "@oh-my-pi/pi-coding-agent/extensibility/extensions";
import { statusLineHost } from "@oh-my-pi/pi-coding-agent/modes/status-line-host";
import type { AgentSession } from "@oh-my-pi/pi-coding-agent/session/agent-session";
import type { SessionManager } from "@oh-my-pi/pi-coding-agent/session/session-manager";
import { cfgToolsApprovalMode } from "@oh-my-pi/pi-coding-agent/tools/settings";
import { modelRegistryShim } from "../shims/model-registry-shim";
import { getVcsSnapshot } from "../shims/pi-natives-vcs-shim";
import type { HostBridge, OmpVcsSnapshot, StreamUsageEvent } from "./host-bridge";

type Span = [text: string, color?: number];

type PastelPalette = {
	readonly pink: number;
	readonly lavender: number;
	readonly blue: number;
	readonly powder: number;
	readonly mint: number;
	readonly peach: number;
	readonly yellow: number;
	readonly gray: number;
	readonly track: number;
	readonly rose: number;
	readonly coral: number;
};

const P_DARK: PastelPalette = {
	pink: 218,
	lavender: 183,
	blue: 153,
	powder: 152,
	mint: 151,
	peach: 223,
	yellow: 222,
	gray: 146,
	track: 240,
	rose: 216,
	coral: 210,
};

const P_LIGHT: PastelPalette = {
	pink: 162,
	lavender: 91,
	blue: 25,
	powder: 31,
	mint: 28,
	peach: 130,
	yellow: 136,
	gray: 242,
	track: 252,
	rose: 160,
	coral: 166,
};

const RESET = "\x1b[0m";
export const BAR_WIDTH = 6;
export const WIDGET_KEY = "openrouter-statusline";
const LIMIT_POLL_MS = 60_000;
const LIMIT_AFTER_TURN_MS = 5_000;
const AGENTS_POLL_MS = 10_000;
const AGENTS_AFTER_TURN_MS = 1_000;

type GuardrailBudget = {
	period: string;
	limit: number;
	spent: number;
	resetsAt: string | null;
};

type LimitState =
	| { status: "loading" }
	| {
			status: "ready";
			limit: number | null;
			spent: number;
			period: string | null;
			resetsAt: string | null;
			guardrails: GuardrailBudget[];
	  }
	| { status: "error"; message: string };

export type StatuslinePreset = "pastelOpenRouter" | "compactIPadSplit" | "minimal" | "hidden";

export interface StatuslineRuntimeConfig {
	enabled: boolean;
	preset: StatuslinePreset;
	openRouterWeeklyLimitUSD?: number | null;
	openRouterMonthlyLimitUSD?: number | null;
}

type StreamUsageAccumulator = {
	input: number;
	output: number;
	cacheRead: number;
	cacheWrite: number;
	cost: number;
};

export interface PastelStatuslineOptions {
	bridge: HostBridge;
	getSession: () => AgentSession | null;
	getSessionManager: () => SessionManager | null;
	getSettings: () => Settings | null;
	getSessionModes: () => ExtensionSessionModes | undefined;
	getModel: () => Model | undefined;
	getWorktreeRoot: () => string;
	setWidget: (key: string, content: string[] | undefined, options?: { placement?: "aboveEditor" | "belowEditor" }) => void;
	onChanged: () => void;
	columns: number;
	isDark?: () => boolean;
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
	return value !== null && typeof value === "object" && !Array.isArray(value)
		? (value as Record<string, unknown>)
		: undefined;
}

function fg(color: number, text: string): string {
	return `\x1b[38;5;${color}m${text}${RESET}`;
}

function paint(spans: Span[]): string {
	let out = "";
	for (const [text, color] of spans) {
		if (!text) continue;
		out += color === undefined ? text : fg(color, text);
	}
	return out;
}

function textWidth(text: string): number {
	if (!text) return 0;
	if (isWasmLoaded()) {
		try {
			return visibleWidth(text, 4);
		} catch {
			// Fallback to code-point count if WASM call fails.
		}
	}
	return Array.from(text).length;
}

function spanWidth(spans: Span[]): number {
	let width = 0;
	for (const [text] of spans) width += textWidth(text);
	return width;
}

export function clipSpans(spans: Span[], width: number, palette: PastelPalette = P_DARK): Span[] {
	if (spanWidth(spans) <= width) return spans;
	if (width <= 1) return [["…", palette.gray]];
	const out: Span[] = [];
	let remaining = width - 1;
	for (const [text, color] of spans) {
		if (remaining <= 0) break;
		const fullW = textWidth(text);
		if (fullW <= remaining) {
			if (text) out.push(color === undefined ? [text] : [text, color]);
			remaining -= fullW;
			continue;
		}
		let part = "";
		for (const ch of text) {
			const cw = textWidth(ch);
			if (cw > remaining) break;
			part += ch;
			remaining -= cw;
		}
		if (part) out.push(color === undefined ? [part] : [part, color]);
		break;
	}
	out.push(["…", palette.gray]);
	return out;
}

function truncateText(text: string, max: number): string {
	if (textWidth(text) <= max) return text;
	if (max <= 1) return "…";
	const target = max - 1;
	let out = "";
	let used = 0;
	for (const ch of text) {
		const cw = textWidth(ch);
		if (used + cw > target) break;
		out += ch;
		used += cw;
	}
	return `${out}…`;
}

export function fmtTokens(value: number): string {
	if (!Number.isFinite(value) || value <= 0) return "0";
	if (value >= 1_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
	if (value >= 1_000) return `${(value / 1_000).toFixed(1)}K`;
	return String(Math.round(value));
}

function finiteNonNegative(value: unknown): number {
	return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0;
}

/** `0`, `0.18`, `2.14`, `100` — two decimals, no trailing zeroes. */
export function fmtAmount(value: number): string {
	if (!Number.isFinite(value)) return "0";
	return Math.max(0, value).toFixed(2).replace(/\.?0+$/, "") || "0";
}

export function fmtUsd(value: number): string {
	return `$${(Number.isFinite(value) ? Math.max(0, value) : 0).toFixed(2)}`;
}

export function barSpans(
	percent: number,
	width: number,
	color: number,
	trackColor: number = P_DARK.track,
): Span[] {
	const clamped = Math.max(0, Math.min(100, Number.isFinite(percent) ? percent : 0));
	const filled = clamped <= 0 ? 0 : Math.max(0, Math.min(width, Math.round((clamped / 100) * width)));
	const spans: Span[] = [];
	if (filled > 0) spans.push(["█".repeat(filled), color]);
	if (filled < width) spans.push(["░".repeat(width - filled), trackColor]);
	return spans;
}

export function contextBarColor(percent: number, palette: PastelPalette = P_DARK): number {
	if (percent >= 90) return palette.coral;
	if (percent >= 70) return palette.peach;
	if (percent >= 50) return palette.yellow;
	return palette.mint;
}

export function limitBarColor(percent: number, palette: PastelPalette = P_DARK): number {
	if (percent >= 90) return palette.coral;
	if (percent >= 75) return palette.rose;
	return palette.pink;
}

function pad2(value: number): string {
	return String(value).padStart(2, "0");
}

export function fmtResetAt(iso: string | null): string | null {
	if (!iso) return null;
	const date = new Date(iso);
	if (Number.isNaN(date.getTime())) return null;
	return `${pad2(date.getDate())}/${pad2(date.getMonth() + 1)} ${pad2(date.getHours())}:${pad2(date.getMinutes())}`;
}

function pushCountSpan(spans: Span[], prefix: string, count: number, color: number): void {
	if (count <= 0) return;
	if (spans.length > 0) spans.push([" ", undefined]);
	spans.push([`${prefix}${count}`, color]);
}

function readVcsSnapshotForRoot(worktreeRoot: string): OmpVcsSnapshot | null {
	const direct = getVcsSnapshot(worktreeRoot);
	if (direct) return direct;
	try {
		const active = statusLineHost.resolveActiveRepo(worktreeRoot);
		if (active?.repoRoot) {
			return getVcsSnapshot(active.repoRoot);
		}
	} catch {
		// Child repo resolution can throw if directory isn't readable in VFS yet.
	}
	return null;
}

function buildGitLine(snap: OmpVcsSnapshot | null, width: number, palette: PastelPalette): string | undefined {
	if (!snap) return undefined;
	const sep: Span = [" │ ", palette.gray];
	const detached = !snap.branch || snap.branch === "(detached)" || snap.branch === "HEAD";
	const branchColor = detached ? palette.rose : palette.blue;
	const rawBranch = detached ? `@${snap.headShortSha || "HEAD"}` : snap.branch!;
	const branchText = truncateText(rawBranch, Math.max(12, Math.min(44, width - 36)));
	const spans: Span[] = [
		["⎇ ", branchColor],
		[branchText, branchColor],
	];

	const staged = Math.max(0, snap.stagedCount ?? 0);
	const dirty = Math.max(0, snap.dirtyCount ?? 0);
	const worktreeParts: Span[] = [];
	pushCountSpan(worktreeParts, "+", staged, palette.mint);
	pushCountSpan(worktreeParts, "~", dirty, palette.peach);
	spans.push(sep, ...(worktreeParts.length > 0 ? worktreeParts : ([["✓ clean", palette.mint]] as Span[])));

	const ahead = Math.max(0, snap.ahead ?? 0);
	const behind = Math.max(0, snap.behind ?? 0);
	const syncParts: Span[] = [];
	pushCountSpan(syncParts, "↑", ahead, palette.powder);
	pushCountSpan(syncParts, "↓", behind, palette.rose);
	if (syncParts.length > 0) spans.push(sep, ...syncParts);

	return paint(clipSpans(spans, width, palette));
}

const PERIOD_ORDER: Record<string, number> = {
	daily: 0,
	weekly: 1,
	monthly: 2,
	total: 3,
};

function normalizeResetInterval(value: unknown): string | null {
	return typeof value === "string" && value.trim() ? value.trim().toLowerCase() : null;
}

function periodRank(period: string): number {
	return PERIOD_ORDER[period] ?? 99;
}

function extractBudgets(data: Record<string, unknown>): Record<string, unknown>[] {
	const rawBudgets = Array.isArray(data.budgets) ? data.budgets : [];
	const budgets: Record<string, unknown>[] = [];
	for (const raw of rawBudgets) {
		const budget = asRecord(raw);
		if (budget) budgets.push(budget);
	}
	return budgets;
}

function parseIsoTimestamp(value: unknown): string | null {
	return typeof value === "string" && value.trim() ? value.trim() : null;
}

function parseGuardrailEntry(budget: Record<string, unknown>): GuardrailBudget | undefined {
	const isKeyLimitOnly = budget.scope === "key_limit" && !budget.guardrail_id && !budget.budget_id;
	if (
		isKeyLimitOnly ||
		typeof budget.limit_usd !== "number" ||
		!Number.isFinite(budget.limit_usd) ||
		budget.limit_usd <= 0
	) {
		return undefined;
	}

	const limit = budget.limit_usd;
	let spent = 0;
	if (typeof budget.spend_usd === "number" && Number.isFinite(budget.spend_usd)) {
		spent = Math.max(0, budget.spend_usd);
	} else if (typeof budget.remaining_usd === "number" && Number.isFinite(budget.remaining_usd)) {
		spent = Math.max(0, limit - budget.remaining_usd);
	}
	const period = normalizeResetInterval(budget.reset_interval) ?? "total";
	const resetsAt = parseIsoTimestamp(budget.resets_at);
	return { period, limit, spent, resetsAt };
}

function parseGuardrails(budgets: Record<string, unknown>[]): GuardrailBudget[] {
	const guardrails: GuardrailBudget[] = [];
	for (const budget of budgets) {
		const entry = parseGuardrailEntry(budget);
		if (entry) guardrails.push(entry);
	}
	guardrails.sort((a, b) => periodRank(a.period) - periodRank(b.period) || a.limit - b.limit);
	return guardrails;
}

function resolveKeySpend(
	data: Record<string, unknown>,
	keyBudget: Record<string, unknown> | undefined,
	limit: number | null,
	period: string | null,
): number {
	if (typeof keyBudget?.spend_usd === "number" && Number.isFinite(keyBudget.spend_usd)) {
		return Math.max(0, keyBudget.spend_usd);
	}
	if (period === "daily" && typeof data.usage_daily === "number" && Number.isFinite(data.usage_daily)) {
		return Math.max(0, data.usage_daily);
	}
	if (period === "weekly" && typeof data.usage_weekly === "number" && Number.isFinite(data.usage_weekly)) {
		return Math.max(0, data.usage_weekly);
	}
	if (period === "monthly" && typeof data.usage_monthly === "number" && Number.isFinite(data.usage_monthly)) {
		return Math.max(0, data.usage_monthly);
	}
	if (typeof data.usage === "number" && Number.isFinite(data.usage)) {
		return Math.max(0, data.usage);
	}
	if (limit !== null && typeof data.limit_remaining === "number" && Number.isFinite(data.limit_remaining)) {
		return Math.max(0, limit - data.limit_remaining);
	}
	return 0;
}

function parseKeyResponse(payload: unknown): LimitState {
	const root = asRecord(payload) ?? {};
	const data = asRecord(root.data) ?? root;
	const budgets = extractBudgets(data);
	const keyBudget = budgets.find(
		budget =>
			budget.scope === "key_limit" &&
			typeof budget.limit_usd === "number" &&
			Number.isFinite(budget.limit_usd) &&
			budget.limit_usd > 0,
	);

	const limit =
		typeof data.limit === "number" && Number.isFinite(data.limit) && data.limit > 0
			? data.limit
			: typeof keyBudget?.limit_usd === "number" &&
					Number.isFinite(keyBudget.limit_usd) &&
					keyBudget.limit_usd > 0
				? keyBudget.limit_usd
				: null;
	const period =
		normalizeResetInterval(data.limit_reset) ?? normalizeResetInterval(keyBudget?.reset_interval);
	const resetsAt =
		parseIsoTimestamp(keyBudget?.resets_at) ??
		parseIsoTimestamp(data.limit_resets_at) ??
		parseIsoTimestamp(data.resets_at);
	const spent = finiteNonNegative(resolveKeySpend(data, keyBudget, limit, period));
	const guardrails = parseGuardrails(budgets);

	return { status: "ready", limit, spent, period, resetsAt, guardrails };
}

function budgetPercent(spent: number, limit: number | null): number {
	if (limit === null || !Number.isFinite(limit) || limit <= 0) return 0;
	return Math.max(0, Math.min(100, (finiteNonNegative(spent) / limit) * 100));
}

function resetSpans(resetsAt: string | null, palette: PastelPalette): Span[] {
	const formatted = fmtResetAt(resetsAt);
	if (!formatted) return [];
	return [
		[" ↻ ", palette.gray],
		[formatted, palette.powder],
	];
}

type GuardrailColumns = {
	periodWidth: number;
	spentWidth: number;
	limitWidth: number;
};

function computeGuardrailColumns(guardrails: GuardrailBudget[]): GuardrailColumns {
	let periodWidth = 0;
	let spentWidth = 0;
	let limitWidth = 0;
	for (const g of guardrails) {
		periodWidth = Math.max(periodWidth, g.period.length);
		spentWidth = Math.max(spentWidth, `${fmtAmount(g.spent)}$`.length);
		limitWidth = Math.max(limitWidth, `${fmtAmount(g.limit)}$`.length);
	}
	return { periodWidth, spentWidth, limitWidth };
}

function buildGuardrailItemSpans(
	guardrail: GuardrailBudget,
	cols: GuardrailColumns,
	palette: PastelPalette,
): Span[] {
	const percent = budgetPercent(guardrail.spent, guardrail.limit);
	const periodText = guardrail.period.padEnd(cols.periodWidth);
	const spentText = `${fmtAmount(guardrail.spent)}$`.padStart(cols.spentWidth);
	const limitText = `${fmtAmount(guardrail.limit)}$`.padEnd(cols.limitWidth);
	return [
		[`${periodText} `, palette.lavender],
		...barSpans(percent, BAR_WIDTH, limitBarColor(percent, palette), palette.track),
		[" ", undefined],
		[spentText, palette.peach],
		[" / ", palette.gray],
		[limitText, palette.blue],
		...resetSpans(guardrail.resetsAt, palette),
	];
}

function buildStackedGuardrailLines(
	guardrails: GuardrailBudget[],
	width: number,
	palette: PastelPalette,
): string[] {
	const prefixText = "global limits: ";
	const indent = " ".repeat(prefixText.length);
	const cols = computeGuardrailColumns(guardrails);
	return guardrails.map((guardrail, index) => {
		const prefix: Span = index === 0 ? [prefixText, palette.gray] : [indent];
		return paint(clipSpans([prefix, ...buildGuardrailItemSpans(guardrail, cols, palette)], width, palette));
	});
}

function buildKeyLimitSpans(
	limit: number | null,
	spent: number,
	period: string | null,
	resetsAt: string | null,
	palette: PastelPalette,
): Span[] {
	const percent = budgetPercent(spent, limit);
	const spans: Span[] = [
		["Key limit ", palette.gray],
		...barSpans(percent, BAR_WIDTH, limitBarColor(percent, palette), palette.track),
		[" ", undefined],
		[`${fmtAmount(spent)}$`, palette.peach],
		[" / ", palette.gray],
		[limit === null ? "unlimited" : `${fmtAmount(limit)}$`, palette.blue],
	];
	if (limit !== null) {
		spans.push([" ", undefined], [`(${period ?? "total"})`, palette.lavender], ...resetSpans(resetsAt, palette));
	}
	return spans;
}

function buildLimitLines(limitState: LimitState, width: number, palette: PastelPalette): string[] {
	if (limitState.status === "loading") {
		return [
			paint(
				clipSpans(
					[["limits ", palette.gray], ...barSpans(0, BAR_WIDTH, palette.pink, palette.track), [" …", palette.lavender]],
					width,
					palette,
				),
			),
		];
	}
	if (limitState.status === "error") {
		return [
			paint(
				clipSpans(
					[
						["limits ", palette.gray],
						...barSpans(0, BAR_WIDTH, palette.pink, palette.track),
						[" ", undefined],
						[limitState.message, palette.coral],
					],
					width,
					palette,
				),
			),
		];
	}

	const { limit, spent, period, resetsAt, guardrails } = limitState;
	const hasKeyLimit = limit !== null;
	const hasGlobalLimits = guardrails.length > 0;

	if (!hasKeyLimit && hasGlobalLimits) {
		return buildStackedGuardrailLines(guardrails, width, palette);
	}

	const keyLimitLine = paint(clipSpans(buildKeyLimitSpans(limit, spent, period, resetsAt, palette), width, palette));
	if (!hasGlobalLimits) {
		return [keyLimitLine];
	}

	return [keyLimitLine, ...buildStackedGuardrailLines(guardrails, width, palette)];
}

function sanitizeStatuslineLine(line: string): string {
	return line
		.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "")
		.replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "");
}

function positiveFiniteLimit(value: unknown): number | null {
	return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : null;
}

function isValidStatuslinePreset(value: unknown): value is StatuslinePreset {
	return (
		value === "pastelOpenRouter" ||
		value === "compactIPadSplit" ||
		value === "minimal" ||
		value === "hidden"
	);
}

function mergeOpenRouterLimitOverrides(
	limitState: LimitState,
	config: StatuslineRuntimeConfig,
	sessionCostFallback: number,
): LimitState {
	const weeklyOverride = positiveFiniteLimit(config.openRouterWeeklyLimitUSD);
	const monthlyOverride = positiveFiniteLimit(config.openRouterMonthlyLimitUSD);
	if (weeklyOverride === null && monthlyOverride === null) {
		return limitState;
	}

	const fallbackSpent = Math.max(0, Number.isFinite(sessionCostFallback) ? sessionCostFallback : 0);
	const guardrails: GuardrailBudget[] =
		limitState.status === "ready" ? limitState.guardrails.map(g => ({ ...g })) : [];

	const applyPeriodOverride = (period: "weekly" | "monthly", limit: number | null) => {
		if (limit === null) return;
		const existing = guardrails.find(g => g.period === period);
		if (existing) {
			existing.limit = limit;
		} else {
			guardrails.push({
				period,
				limit,
				spent: fallbackSpent,
				resetsAt: null,
			});
		}
	};

	applyPeriodOverride("weekly", weeklyOverride);
	applyPeriodOverride("monthly", monthlyOverride);
	guardrails.sort((a, b) => periodRank(a.period) - periodRank(b.period) || a.limit - b.limit);

	if (limitState.status === "ready") {
		return {
			...limitState,
			guardrails,
		};
	}

	return {
		status: "ready",
		limit: null,
		spent: fallbackSpent,
		period: null,
		resetsAt: null,
		guardrails,
	};
}

function hasOpenRouterKey(): boolean {
	return modelRegistryShim
		.getProviders()
		.some(provider => provider.kind.toLowerCase() === "openrouter" && Boolean(provider.hasKey));
}

function countRunningRemoteAgents(data: unknown): number {
	const items = Array.isArray(data)
		? data
		: Array.isArray(asRecord(data)?.sessions)
			? (asRecord(data)!.sessions as unknown[])
			: [];
	let count = 0;
	for (const raw of items) {
		const item = asRecord(raw);
		if (!item) continue;
		const status = typeof item.status === "string" ? item.status.toLowerCase() : "";
		if (!status || status === "running" || status === "queued" || status === "waitingpermission") {
			count += 1;
		}
	}
	return count;
}

export class PastelStatuslineController {
	readonly #opts: PastelStatuslineOptions;
	#columns: number;
	#timer: ReturnType<typeof setInterval> | undefined;
	#disposed = false;
	#lastOutput = "";
	#lastRenderedLines: string[] = [];
	#config: StatuslineRuntimeConfig = {
		enabled: true,
		preset: "pastelOpenRouter",
		openRouterWeeklyLimitUSD: null,
		openRouterMonthlyLimitUSD: null,
	};
	#lastLimitFetch = 0;
	#limitState: LimitState = { status: "loading" };
	#limitInFlight: Promise<void> | undefined;
	#hadOpenRouterKey: boolean | null = null;
	#lastAgentsFetch = 0;
	#agentsInFlight: Promise<void> | undefined;
	#agentsAbort: AbortController | undefined;
	#remoteSubagentCount = 0;
	#streamUsage: StreamUsageAccumulator = {
		input: 0,
		output: 0,
		cacheRead: 0,
		cacheWrite: 0,
		cost: 0,
	};

	constructor(options: PastelStatuslineOptions) {
		this.#opts = options;
		this.#columns = Math.max(24, Math.floor(options.columns || 100));
	}

	#palette(): PastelPalette {
		return (this.#opts.isDark?.() ?? true) ? P_DARK : P_LIGHT;
	}

	configure(config: Partial<StatuslineRuntimeConfig>): void {
		if (!config || typeof config !== "object") return;
		if (typeof config.enabled === "boolean") {
			this.#config.enabled = config.enabled;
		}
		if (isValidStatuslinePreset(config.preset)) {
			this.#config.preset = config.preset;
		}
		if ("openRouterWeeklyLimitUSD" in config) {
			this.#config.openRouterWeeklyLimitUSD = positiveFiniteLimit(config.openRouterWeeklyLimitUSD);
		}
		if ("openRouterMonthlyLimitUSD" in config) {
			this.#config.openRouterMonthlyLimitUSD = positiveFiniteLimit(config.openRouterMonthlyLimitUSD);
		}
		this.refresh(true);
	}

	getConfig(): StatuslineRuntimeConfig {
		return { ...this.#config };
	}

	getLastRenderedLines(): string[] {
		return [...this.#lastRenderedLines];
	}

	start(): void {
		if (this.#disposed) return;
		this.#lastOutput = "";
		this.#hadOpenRouterKey = hasOpenRouterKey();
		this.refresh(true);
		if (!this.#timer) {
			this.#timer = setInterval(() => {
				if (this.#disposed) return;
				this.refresh();
				if (hasOpenRouterKey()) {
					void this.#fetchLimit(LIMIT_POLL_MS);
				}
				void this.#fetchAgentsCount(AGENTS_POLL_MS);
			}, 1000);
			if (typeof (this.#timer as { unref?: () => void }).unref === "function") {
				(this.#timer as { unref: () => void }).unref();
			}
		}
		if (this.#hadOpenRouterKey) {
			void this.#fetchLimit(0);
		}
		void this.#fetchAgentsCount(0);
	}

	refresh(force = false): void {
		if (this.#disposed) return;
		const hasKey = hasOpenRouterKey();
		if (hasKey !== this.#hadOpenRouterKey) {
			this.#hadOpenRouterKey = hasKey;
			if (hasKey) {
				this.#limitState = { status: "loading" };
				this.#lastLimitFetch = 0;
				void this.#fetchLimit(0);
			} else {
				this.#limitState = { status: "loading" };
				this.#lastLimitFetch = 0;
			}
		}
		this.#render(force);
	}

	notifyTurnEnded(): void {
		if (this.#disposed) return;
		this.refresh(true);
		if (hasOpenRouterKey()) {
			void this.#fetchLimit(LIMIT_AFTER_TURN_MS);
		}
		void this.#fetchAgentsCount(AGENTS_AFTER_TURN_MS);
	}

	retryLimitIfErrored(): void {
		if (this.#disposed || !hasOpenRouterKey()) return;
		if (this.#limitState.status !== "error") return;
		this.#limitState = { status: "loading" };
		this.#lastLimitFetch = 0;
		this.refresh(true);
		void this.#fetchLimit(0);
	}

	recordStreamUsage(ev: StreamUsageEvent): void {
		if (this.#disposed) return;
		const u = ev.usage;
		this.#streamUsage.input += finiteNonNegative(u?.input);
		this.#streamUsage.output += finiteNonNegative(u?.output);
		this.#streamUsage.cacheRead += finiteNonNegative(u?.cacheRead);
		this.#streamUsage.cacheWrite += finiteNonNegative(u?.cacheWrite);
		this.#streamUsage.cost += finiteNonNegative(u?.cost?.total);
		this.refresh();
	}

	resize(columns: number): void {
		this.#columns = Math.max(24, Math.floor(columns || 100));
		this.refresh();
	}

	resetSessionStats(): void {
		this.#streamUsage = {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			cost: 0,
		};
		this.refresh(true);
	}

	dispose(): void {
		if (this.#disposed) return;
		this.#disposed = true;
		if (this.#timer) {
			clearInterval(this.#timer);
			this.#timer = undefined;
		}
		this.#agentsAbort?.abort();
		this.#agentsAbort = undefined;
		this.#agentsInFlight = undefined;
		this.#limitInFlight = undefined;
		this.#lastOutput = "";
		this.#lastRenderedLines = [];
		try {
			this.#opts.setWidget(WIDGET_KEY, undefined, { placement: "belowEditor" });
		} catch {
			// UI can disappear mid-shutdown; ignore.
		}
	}

	#resolveMode(approvalMode: string): string {
		const state = this.#opts.getSessionModes()?.getState?.();
		if (state) {
			for (const key of ["plan", "vibe", "precise", "goal", "loop"]) {
				const status = state[key]?.status;
				if (status && status !== "inactive") return status === "paused" ? `${key} (paused)` : key;
			}
		}
		return approvalMode;
	}

	#approvalMode(): string {
		try {
			const settings = this.#opts.getSettings();
			if (!settings) return "yolo";
			const value = cfgToolsApprovalMode.get(settings);
			return typeof value === "string" && value ? value : "yolo";
		} catch {
			return "yolo";
		}
	}

	#thinkingLevel(model: Model | undefined): string | undefined {
		try {
			const session = this.#opts.getSession();
			const level = session?.thinkingLevel;
			if (level) return level;
			if ((model as { thinking?: unknown } | undefined)?.thinking || model?.reasoning) {
				return "auto";
			}
			return undefined;
		} catch {
			return undefined;
		}
	}

	#subagentCount(): number {
		let localRunning = 0;
		try {
			const snapshot = this.#opts.getSession()?.getAsyncJobSnapshot?.({ recentLimit: 0 });
			localRunning = (snapshot?.running ?? []).filter(job => job?.type === "task").length;
		} catch {
			localRunning = 0;
		}
		return localRunning + this.#remoteSubagentCount;
	}

	#branchBadge(snap: OmpVcsSnapshot | null, maxLen: number, palette: PastelPalette): { text: string; color: number } | null {
		if (!snap) return null;
		const detached = !snap.branch || snap.branch === "(detached)" || snap.branch === "HEAD";
		const color = detached ? palette.rose : palette.blue;
		const raw = detached ? `@${snap.headShortSha || "HEAD"}` : snap.branch!;
		return { text: truncateText(raw, Math.max(8, maxLen)), color };
	}

	#collectMetrics() {
		const model = this.#opts.getModel();
		const vcsSnapshot = readVcsSnapshotForRoot(this.#opts.getWorktreeRoot());
		const modelNameRaw = model?.name || model?.id || "no model";
		const thinking = this.#thinkingLevel(model);

		const usage = this.#opts.getSessionManager()?.getUsageStatistics?.() ?? {};
		const smInput = finiteNonNegative(usage.input) + finiteNonNegative(usage.orchestrationInput);
		const smOutput = finiteNonNegative(usage.output) + finiteNonNegative(usage.orchestrationOutput);
		const smCache =
			finiteNonNegative(usage.cacheRead) +
			finiteNonNegative(usage.cacheWrite) +
			finiteNonNegative(usage.orchestrationCacheRead);
		const smCost = finiteNonNegative(usage.cost) + finiteNonNegative(usage.subagentCost);

		const input = Math.max(smInput, finiteNonNegative(this.#streamUsage.input));
		const output = Math.max(smOutput, finiteNonNegative(this.#streamUsage.output));
		const cache = Math.max(
			smCache,
			finiteNonNegative(this.#streamUsage.cacheRead) + finiteNonNegative(this.#streamUsage.cacheWrite),
		);
		const totalTokens = input + output + cache;
		const cost = Math.max(smCost, finiteNonNegative(this.#streamUsage.cost));

		const contextUsage = this.#opts.getSession()?.getContextUsage?.();
		const contextTokens = finiteNonNegative(contextUsage?.tokens);
		const contextWindow = finiteNonNegative(contextUsage?.contextWindow ?? model?.contextWindow);
		const rawPercent = contextUsage?.percent;
		const contextPercent =
			typeof rawPercent === "number" && Number.isFinite(rawPercent)
				? Math.max(0, Math.min(100, rawPercent))
				: contextWindow > 0
					? Math.max(0, Math.min(100, (contextTokens / contextWindow) * 100))
					: 0;

		return {
			model,
			modelNameRaw,
			thinking,
			vcsSnapshot,
			input,
			output,
			cache,
			totalTokens,
			cost,
			contextTokens,
			contextWindow,
			contextPercent,
		};
	}

	#buildMinimalLines(width: number, palette: PastelPalette): string[] {
		const sep: Span = [" │ ", palette.gray];
		const m = this.#collectMetrics();
		const branch = this.#branchBadge(m.vcsSnapshot, Math.max(10, Math.floor(width / 4)), palette);
		const modelName = truncateText(m.modelNameRaw, Math.max(8, Math.min(28, width - 36)));
		const spans: Span[] = [];
		if (branch) {
			spans.push(["⎇ ", branch.color], [branch.text, branch.color], sep);
		}
		spans.push(
			["● ", palette.pink],
			[modelName, palette.lavender],
			sep,
			["ctx ", palette.gray],
			[`${m.contextPercent.toFixed(1)}%`, palette.yellow],
			sep,
			[fmtUsd(m.cost), palette.pink],
		);
		return [paint(clipSpans(spans, width, palette))];
	}

	#buildCompactIPadSplitLines(width: number, palette: PastelPalette): string[] {
		const sep: Span = [" │ ", palette.gray];
		const m = this.#collectMetrics();
		const branch = this.#branchBadge(m.vcsSnapshot, Math.max(10, Math.floor(width / 3)), palette);
		const modelName = truncateText(m.modelNameRaw, Math.max(8, Math.min(28, width - 28)));

		const line1: Span[] = [];
		if (branch) {
			line1.push(["⎇ ", branch.color], [branch.text, branch.color], sep);
		}
		line1.push(["● ", palette.pink], [modelName, palette.lavender]);
		if (m.thinking) {
			line1.push([" ", undefined], [`[${m.thinking}]`, palette.peach]);
		}

		const line2: Span[] = [
			["ctx ", palette.gray],
			...barSpans(m.contextPercent, BAR_WIDTH, contextBarColor(m.contextPercent, palette), palette.track),
			[" ", undefined],
			[`${m.contextPercent.toFixed(1)}%`, palette.yellow],
			sep,
			[fmtUsd(m.cost), palette.pink],
		];

		return [paint(clipSpans(line1, width, palette)), paint(clipSpans(line2, width, palette))];
	}

	#buildLines(width: number): string[] {
		if (!this.#config.enabled || this.#config.preset === "hidden") {
			return [];
		}
		const palette = this.#palette();
		if (this.#config.preset === "minimal") {
			return this.#buildMinimalLines(width, palette);
		}
		if (this.#config.preset === "compactIPadSplit") {
			return this.#buildCompactIPadSplitLines(width, palette);
		}

		const lines: string[] = [];
		const sep: Span = [" │ ", palette.gray];
		const m = this.#collectMetrics();

		// Line 1: dedicated Git status line (when inside a git repository).
		const gitLine = buildGitLine(m.vcsSnapshot, width, palette);
		if (gitLine) lines.push(gitLine);

		// Line 2: model, thinking level, mode, sub-agents.
		const modelName = truncateText(m.modelNameRaw, Math.max(8, Math.min(34, width - 38)));
		const modelLine: Span[] = [["● ", palette.pink], [modelName, palette.lavender]];
		if (m.thinking) modelLine.push([" ", undefined], [`[${m.thinking}]`, palette.peach]);
		modelLine.push(
			sep,
			["mode ", palette.gray],
			[this.#resolveMode(this.#approvalMode()), palette.mint],
			sep,
			["sub-agents ", palette.gray],
			[String(this.#subagentCount()), palette.yellow],
		);
		lines.push(paint(clipSpans(modelLine, width, palette)));

		// Line 3: context, tokens, session cost.
		const contextHead: Span[] = [
			["context ", palette.gray],
			...barSpans(m.contextPercent, BAR_WIDTH, contextBarColor(m.contextPercent, palette), palette.track),
			[" ", undefined],
			[`${m.contextPercent.toFixed(1)}%`, palette.yellow],
			[" ", undefined],
			[`(${fmtTokens(m.contextTokens)}/${fmtTokens(m.contextWindow)})`, palette.powder],
		];
		const tokensFull: Span[] = [
			[" · tokens ", palette.gray],
			[fmtTokens(m.totalTokens), palette.peach],
			[" (", palette.gray],
			["in ", palette.gray],
			[fmtTokens(m.input), palette.powder],
			[" out ", palette.gray],
			[fmtTokens(m.output), palette.mint],
			[" cache ", palette.gray],
			[fmtTokens(m.cache), palette.lavender],
			[")", palette.gray],
		];
		const tokensMedium: Span[] = [[" · tokens ", palette.gray], [fmtTokens(m.totalTokens), palette.peach]];
		const costSpan: Span[] = [sep, [fmtUsd(m.cost), palette.pink]];

		let line3: Span[] = [...contextHead, ...tokensFull, ...costSpan];
		if (spanWidth(line3) > width) line3 = [...contextHead, ...tokensMedium, ...costSpan];
		if (spanWidth(line3) > width) line3 = [...contextHead, ...costSpan];
		if (spanWidth(line3) > width) {
			line3 = [
				["ctx ", palette.gray],
				...barSpans(m.contextPercent, BAR_WIDTH, contextBarColor(m.contextPercent, palette), palette.track),
				[" ", undefined],
				[`${m.contextPercent.toFixed(1)}%`, palette.yellow],
				...costSpan,
			];
		}
		lines.push(paint(clipSpans(line3, width, palette)));

		// Line 4+: OpenRouter key limit & global guardrails (only when OpenRouter has a key).
		if (hasOpenRouterKey()) {
			const effectiveLimitState = mergeOpenRouterLimitOverrides(this.#limitState, this.#config, m.cost);
			lines.push(...buildLimitLines(effectiveLimitState, width, palette));
		}

		return lines;
	}

	#render(force = false): void {
		if (this.#disposed) return;
		const isHidden = !this.#config.enabled || this.#config.preset === "hidden";
		const width = Math.max(24, this.#columns - 4);
		const lines = isHidden ? [] : this.#buildLines(width);
		const output = lines.join("\n");
		const changed = output !== this.#lastOutput;
		if (!force && !changed) return;
		this.#lastOutput = output;
		this.#lastRenderedLines = lines.map(sanitizeStatuslineLine);
		try {
			this.#opts.setWidget(WIDGET_KEY, isHidden ? undefined : lines, { placement: "belowEditor" });
			if (changed) {
				this.#opts.onChanged();
			}
		} catch {
			// UI can disappear mid-shutdown; ignore.
		}
	}

	async #fetchLimit(minIntervalMs = LIMIT_POLL_MS): Promise<void> {
		if (this.#disposed || !hasOpenRouterKey()) return;
		const now = Date.now();
		if (this.#limitInFlight) return this.#limitInFlight;
		if (now - this.#lastLimitFetch < minIntervalMs) return;
		this.#lastLimitFetch = now;
		const run = (async () => {
			try {
				const reply = await this.#opts.bridge.fetchOpenRouterKeyInfo();
				if (this.#disposed || !hasOpenRouterKey()) return;
				if (!reply.ok || !reply.data) {
					const fallback =
						reply.status === 401 || reply.status === 403
							? `key rejected (${reply.status})`
							: reply.status > 0
								? `HTTP ${reply.status}`
								: "unavailable";
					this.#limitState = {
						status: "error",
						message: reply.error || fallback,
					};
					return;
				}
				this.#limitState = parseKeyResponse(reply.data);
			} catch (error) {
				if (this.#disposed) return;
				this.#limitState = {
					status: "error",
					message: error instanceof Error && /timeout|abort/i.test(error.message) ? "timeout" : "unavailable",
				};
			} finally {
				if (this.#limitInFlight === run) this.#limitInFlight = undefined;
				this.refresh(true);
			}
		})();
		this.#limitInFlight = run;
		return run;
	}

	async #fetchAgentsCount(minIntervalMs = AGENTS_POLL_MS): Promise<void> {
		if (this.#disposed) return;
		const now = Date.now();
		if (this.#agentsInFlight) return this.#agentsInFlight;
		if (now - this.#lastAgentsFetch < minIntervalMs) return;
		this.#lastAgentsFetch = now;

		const controller = new AbortController();
		this.#agentsAbort = controller;
		const timeoutId = setTimeout(() => controller.abort(), 2500);
		if (typeof (timeoutId as { unref?: () => void }).unref === "function") {
			(timeoutId as { unref: () => void }).unref();
		}

		const run = (async () => {
			try {
				const res = await this.#opts.bridge.agentsList(
					{ worktreeRoot: this.#opts.getWorktreeRoot() },
					controller.signal,
				);
				if (this.#disposed || !res.ok) return;
				const nextCount = countRunningRemoteAgents(res.data);
				if (nextCount !== this.#remoteSubagentCount) {
					this.#remoteSubagentCount = nextCount;
					this.refresh();
				}
			} catch {
				// Ignore timeout/abort or unavailable agents handler.
			} finally {
				clearTimeout(timeoutId);
				if (this.#agentsAbort === controller) this.#agentsAbort = undefined;
				if (this.#agentsInFlight === run) this.#agentsInFlight = undefined;
			}
		})();
		this.#agentsInFlight = run;
		return run;
	}
}
