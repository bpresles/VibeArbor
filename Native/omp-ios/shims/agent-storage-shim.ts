import { enqueueOmpStoreOp, flushOmpStores, setOmpStoreTransport } from "./omp-kv-transport";
export { flushOmpStores, setOmpStoreTransport };

export const SCHEMA_VERSION = 8;
const FRECENCY_HALF_LIFE_SEC = 7 * 24 * 60 * 60;
const MODEL_PERF_DECAY_AT = 256;

export interface ModelPerfSample {
	outputTokens: number;
	durationMs: number;
	ttftMs?: number;
}

export interface ModelPerfStats {
	samples: number;
	tps: number;
	ttftMs: number | null;
}

export type UsageKind = "command" | "hint";

export interface UsageStat {
	count: number;
	frecency: number;
	frecencyAt: number;
}

export interface AgentStorageApi {
	getCache(key: string): string | null;
	setCache(key: string, value: string, expiresAtSec: number): void;
	listAuthCredentials(provider?: string, includeDisabled?: boolean): Promise<unknown[]>;
	recordModelUsage(modelKey: string): void;
	getModelUsageOrder(): string[];
	recordModelPerf(modelKey: string, sample: ModelPerfSample, serviceTier?: string | null): Promise<void>;
	getModelPerf(): Map<string, ModelPerfStats>;
	claimNotice(key: string, expiresAtMs: number): boolean;
}

export function modelPerfKey(modelKey: string, serviceTier?: string | null): string {
	return serviceTier && serviceTier !== "auto" && serviceTier !== "default" ? `${modelKey}@${serviceTier}` : modelKey;
}

export function decayFrecency(score: number, fromSec: number, toSec: number): number {
	return toSec > fromSec ? score * 2 ** ((fromSec - toSec) / FRECENCY_HALF_LIFE_SEC) : score;
}

interface StoredModelPerfRow {
	samples: number;
	outputTokens: number;
	genMs: number;
	ttftSamples: number;
	ttftMs: number;
}

interface StoredUsageRow {
	count: number;
	lastUsedAt: number;
	frecency: number;
	frecencyAt: number;
}

interface StoredCacheRow {
	value: string;
	expiresAtSec: number;
}

export interface AgentStorageHydratePayload {
	settings?: Record<string, unknown> | null;
	modelUsage?: Record<string, number>;
	usage?: Partial<Record<UsageKind, Record<string, StoredUsageRow>>>;
	modelPerf?: Record<string, StoredModelPerfRow>;
	notices?: Record<string, number>;
	cache?: Record<string, StoredCacheRow>;
}

const instances = new Map<string, AgentStorage>();
const hydratedPayloads = new Map<string, AgentStorageHydratePayload>();

export function hydrateAgentStorage(payload: AgentStorageHydratePayload, dbPath = "default"): void {
	hydratedPayloads.set(dbPath, payload);
	const existing = instances.get(dbPath) ?? instances.get("/workspace/.omp/agent/agent.db");
	if (existing) {
		existing.applyHydration(payload);
	} else {
		for (const inst of instances.values()) {
			inst.applyHydration(payload);
		}
	}
}

export class AgentStorage implements AgentStorageApi {
	readonly #dbPath: string;
	#legacySettings: Record<string, unknown> | null = null;
	#modelUsage = new Map<string, number>();
	#usage: Record<UsageKind, Map<string, StoredUsageRow>> = {
		command: new Map(),
		hint: new Map(),
	};
	#modelPerf = new Map<string, StoredModelPerfRow>();
	#notices = new Map<string, number>();
	#cache = new Map<string, StoredCacheRow>();

	private constructor(dbPath: string) {
		this.#dbPath = dbPath;
		const initial = hydratedPayloads.get(dbPath) ?? hydratedPayloads.get("default");
		if (initial) this.applyHydration(initial);
	}

	static async open(dbPath = "/workspace/.omp/agent/agent.db"): Promise<AgentStorage> {
		let inst = instances.get(dbPath);
		if (!inst) {
			inst = new AgentStorage(dbPath);
			instances.set(dbPath, inst);
		}
		return inst;
	}

	static close(): void {
		for (const inst of instances.values()) {
			inst.close();
		}
		instances.clear();
	}

	applyHydration(payload: AgentStorageHydratePayload): void {
		if (payload.settings !== undefined) {
			this.#legacySettings = payload.settings ? { ...payload.settings } : null;
		}
		if (payload.modelUsage) {
			for (const [k, ts] of Object.entries(payload.modelUsage)) this.#modelUsage.set(k, ts);
		}
		if (payload.usage) {
			for (const kind of ["command", "hint"] as const) {
				const entries = payload.usage[kind];
				if (!entries) continue;
				for (const [name, row] of Object.entries(entries)) this.#usage[kind].set(name, { ...row });
			}
		}
		if (payload.modelPerf) {
			for (const [k, row] of Object.entries(payload.modelPerf)) this.#modelPerf.set(k, { ...row });
		}
		if (payload.notices) {
			for (const [k, exp] of Object.entries(payload.notices)) this.#notices.set(k, exp);
		}
		if (payload.cache) {
			for (const [k, row] of Object.entries(payload.cache)) this.#cache.set(k, { ...row });
		}
	}

	close(): void {
		void flushOmpStores();
	}

	getSettings(): Record<string, unknown> | null {
		return this.#legacySettings ? { ...this.#legacySettings } : null;
	}

	clearMigratedSettings(): void {
		this.#legacySettings = null;
		enqueueOmpStoreOp({ type: "ompStore.delete", store: "agent", key: "settings" });
	}

	recordModelUsage(modelKey: string): void {
		const now = Date.now();
		this.#modelUsage.set(modelKey, now);
		enqueueOmpStoreOp({ type: "ompStore.set", store: "agent", key: `modelUsage:${modelKey}`, value: now });
	}

	getModelUsageOrder(): string[] {
		return [...this.#modelUsage.entries()].sort((a, b) => b[1] - a[1]).map(([k]) => k);
	}

	recordUsage(kind: UsageKind, name: string): void {
		const nowSec = Math.floor(Date.now() / 1000);
		const prev = this.#usage[kind].get(name);
		const next: StoredUsageRow = prev
			? {
					count: prev.count + 1,
					lastUsedAt: nowSec,
					frecency: decayFrecency(prev.frecency, prev.frecencyAt, nowSec) + 1,
					frecencyAt: nowSec,
				}
			: { count: 1, lastUsedAt: nowSec, frecency: 1, frecencyAt: nowSec };
		this.#usage[kind].set(name, next);
		enqueueOmpStoreOp({ type: "ompStore.set", store: "agent", key: `usage:${kind}:${name}`, value: next });
	}

	listUsage(kind: UsageKind): Map<string, UsageStat> {
		const nowSec = Math.floor(Date.now() / 1000);
		const out = new Map<string, UsageStat>();
		for (const [name, row] of this.#usage[kind].entries()) {
			out.set(name, {
				count: row.count,
				frecency: decayFrecency(row.frecency, row.frecencyAt, nowSec),
				frecencyAt: nowSec,
			});
		}
		return out;
	}

	async recordModelPerf(modelKey: string, sample: ModelPerfSample, serviceTier?: string | null): Promise<void> {
		if (!Number.isFinite(sample.outputTokens) || sample.outputTokens <= 0) return;
		if (!Number.isFinite(sample.durationMs) || sample.durationMs <= 0) return;
		const key = modelPerfKey(modelKey, serviceTier);
		const validTtft =
			sample.ttftMs !== undefined && Number.isFinite(sample.ttftMs) && sample.ttftMs > 0 && sample.ttftMs < sample.durationMs
				? sample.ttftMs
				: undefined;
		let row = this.#modelPerf.get(key) ?? { samples: 0, outputTokens: 0, genMs: 0, ttftSamples: 0, ttftMs: 0 };
		if (row.samples >= MODEL_PERF_DECAY_AT) {
			row = {
				samples: row.samples / 2,
				outputTokens: row.outputTokens / 2,
				genMs: row.genMs / 2,
				ttftSamples: row.ttftSamples / 2,
				ttftMs: row.ttftMs / 2,
			};
		}
		row = {
			samples: row.samples + 1,
			outputTokens: row.outputTokens + sample.outputTokens,
			genMs: row.genMs + sample.durationMs,
			ttftSamples: row.ttftSamples + (validTtft !== undefined ? 1 : 0),
			ttftMs: row.ttftMs + (validTtft ?? 0),
		};
		this.#modelPerf.set(key, row);
		enqueueOmpStoreOp({ type: "ompStore.set", store: "agent", key: `modelPerf:${key}`, value: row });
	}

	getModelPerf(): Map<string, ModelPerfStats> {
		const out = new Map<string, ModelPerfStats>();
		for (const [key, row] of this.#modelPerf.entries()) {
			if (row.genMs <= 0 || row.outputTokens <= 0) continue;
			out.set(key, {
				samples: row.samples,
				tps: (row.outputTokens * 1000) / row.genMs,
				ttftMs: row.ttftSamples > 0 ? row.ttftMs / row.ttftSamples : null,
			});
		}
		return out;
	}

	async backfillModelPerfFromStats(_statsDbPath: string): Promise<number> {
		return 0;
	}

	claimNotice(key: string, expiresAtMs: number): boolean {
		const now = Date.now();
		for (const [k, exp] of this.#notices.entries()) {
			if (exp <= now) {
				this.#notices.delete(k);
				enqueueOmpStoreOp({ type: "ompStore.delete", store: "agent", key: `notice:${k}` });
			}
		}
		if (this.#notices.has(key)) return false;
		this.#notices.set(key, expiresAtMs);
		enqueueOmpStoreOp({ type: "ompStore.set", store: "agent", key: `notice:${key}`, value: expiresAtMs });
		return true;
	}

	async listAuthCredentials(_provider?: string, _includeDisabled = false): Promise<unknown[]> {
		return [];
	}

	getCache(key: string): string | null {
		const row = this.#cache.get(key);
		if (!row) return null;
		const nowSec = Math.floor(Date.now() / 1000);
		if (row.expiresAtSec <= nowSec) {
			this.#cache.delete(key);
			enqueueOmpStoreOp({ type: "ompStore.delete", store: "agent", key: `cache:${key}` });
			return null;
		}
		return row.value;
	}

	setCache(key: string, value: string, expiresAtSec: number): void {
		const row: StoredCacheRow = { value, expiresAtSec };
		this.#cache.set(key, row);
		enqueueOmpStoreOp({ type: "ompStore.set", store: "agent", key: `cache:${key}`, value: row });
	}
}
