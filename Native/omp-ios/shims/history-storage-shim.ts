import { enqueueOmpStoreOp, flushOmpStores } from "./omp-kv-transport";

export const HISTORY_RING_CAPACITY = 500;

export interface HistoryEntry {
	id: number;
	prompt: string;
	created_at: number;
	cwd?: string;
	sessionId?: string;
	useCount: number;
}

export interface HistoryFilter {
	cwd?: string;
	sessionId?: string;
	window?: { since?: number; until?: number };
}

function normalizePrompt(prompt: string): string {
	return prompt
		.replace(/\r\n?/g, "\n")
		.replace(/[^\S\n]+\n/g, "\n")
		.trim();
}

function matchesFilter(entry: HistoryEntry, filter: HistoryFilter): boolean {
	if (filter.cwd !== undefined && entry.cwd !== filter.cwd) return false;
	if (filter.sessionId !== undefined && entry.sessionId !== filter.sessionId) return false;
	const createdMs = entry.created_at * 1000;
	if (filter.window?.since !== undefined && createdMs < filter.window.since) return false;
	if (filter.window?.until !== undefined && createdMs >= filter.window.until) return false;
	return true;
}

const instances = new Map<string, HistoryStorage>();
let hydratedEntries: HistoryEntry[] = [];

export function hydrateHistoryStorage(entries: HistoryEntry[]): void {
	hydratedEntries = entries.slice(-HISTORY_RING_CAPACITY).map(e => ({ ...e }));
	for (const inst of instances.values()) {
		inst.applyHydration(hydratedEntries);
	}
}

export class HistoryStorage {
	#entries: HistoryEntry[] = [];
	#nextId = 1;
	#sessionResolver?: () => string | undefined;
	#addListener?: () => void;
	#errorListener?: (error: unknown) => void;

	private constructor() {
		if (hydratedEntries.length > 0) this.applyHydration(hydratedEntries);
	}

	static open(dbPath = "/workspace/.omp/agent/history.db"): HistoryStorage {
		let inst = instances.get(dbPath);
		if (!inst) {
			inst = new HistoryStorage();
			instances.set(dbPath, inst);
		}
		return inst;
	}

	static close(): void {
		for (const inst of instances.values()) inst.close();
		instances.clear();
	}

	applyHydration(entries: HistoryEntry[]): void {
		this.#entries = entries.slice(-HISTORY_RING_CAPACITY).map(e => ({ ...e }));
		for (const e of this.#entries) {
			if (e.id >= this.#nextId) this.#nextId = e.id + 1;
		}
	}

	setSessionResolver(resolver: () => string | undefined): void {
		this.#sessionResolver = resolver;
	}

	setAddListener(listener: () => void): void {
		this.#addListener = listener;
	}

	setErrorListener(listener: (error: unknown) => void): void {
		this.#errorListener = listener;
	}

	async add(prompt: string, cwd?: string, sessionId?: string): Promise<void> {
		const norm = normalizePrompt(prompt);
		if (!norm) return;
		try {
			const nowSec = Math.floor(Date.now() / 1000);
			const resolvedSessionId = sessionId ?? this.#sessionResolver?.();
			const existingIdx = this.#entries.findIndex(e => e.prompt === norm);
			let entry: HistoryEntry;
			if (existingIdx >= 0) {
				const prev = this.#entries.splice(existingIdx, 1)[0]!;
				entry = {
					...prev,
					created_at: nowSec,
					cwd: cwd ?? prev.cwd,
					sessionId: resolvedSessionId ?? prev.sessionId,
					useCount: prev.useCount + 1,
				};
			} else {
				entry = {
					id: this.#nextId++,
					prompt: norm,
					created_at: nowSec,
					cwd,
					sessionId: resolvedSessionId,
					useCount: 1,
				};
			}
			this.#entries.push(entry);
			while (this.#entries.length > HISTORY_RING_CAPACITY) {
				const evicted = this.#entries.shift();
				if (evicted) {
					enqueueOmpStoreOp({ type: "ompStore.delete", store: "history", key: `entry:${evicted.id}` });
				}
			}
			enqueueOmpStoreOp({ type: "ompStore.set", store: "history", key: `entry:${entry.id}`, value: entry });
			this.#addListener?.();
		} catch (err) {
			this.#errorListener?.(err);
		}
	}

	async flush(): Promise<void> {
		await flushOmpStores();
	}

	delete(id: number): void {
		const idx = this.#entries.findIndex(e => e.id === id);
		if (idx >= 0) {
			this.#entries.splice(idx, 1);
			enqueueOmpStoreOp({ type: "ompStore.delete", store: "history", key: `entry:${id}` });
		}
	}

	getRecent(limit: number, filter: HistoryFilter = {}): HistoryEntry[] {
		const safeLimit = Math.max(0, Math.floor(limit));
		if (safeLimit === 0) return [];
		const out: HistoryEntry[] = [];
		for (let i = this.#entries.length - 1; i >= 0 && out.length < safeLimit; i--) {
			const e = this.#entries[i]!;
			if (matchesFilter(e, filter)) out.push({ ...e });
		}
		return out;
	}

	search(query: string, limit: number, filter: HistoryFilter = {}): HistoryEntry[] {
		const safeLimit = Math.max(0, Math.floor(limit));
		if (safeLimit === 0) return [];
		const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
		if (terms.length === 0) return [];
		const out: HistoryEntry[] = [];
		for (let i = this.#entries.length - 1; i >= 0 && out.length < safeLimit; i--) {
			const e = this.#entries[i]!;
			if (!matchesFilter(e, filter)) continue;
			const lower = e.prompt.toLowerCase();
			if (terms.every(t => lower.includes(t))) out.push({ ...e });
		}
		return out;
	}

	*searchSteps(query: string, limit: number, filter: HistoryFilter = {}): Generator<void, HistoryEntry[], void> {
		yield;
		return this.search(query, limit, filter);
	}

	searchWords(words: { test(s: string): boolean }, limit: number, filter: HistoryFilter = {}): HistoryEntry[] {
		const safeLimit = Math.max(0, Math.floor(limit));
		if (safeLimit === 0) return [];
		const out: HistoryEntry[] = [];
		for (let i = this.#entries.length - 1; i >= 0 && out.length < safeLimit; i--) {
			const e = this.#entries[i]!;
			if (matchesFilter(e, filter) && words.test(e.prompt)) out.push({ ...e });
		}
		return out;
	}

	matchingSessionExcerpts(query: string, limit = 500, sessionIds?: ReadonlySet<string>): Map<string, string> {
		const out = new Map<string, string>();
		const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
		if (terms.length === 0) return out;
		for (let i = this.#entries.length - 1; i >= 0 && out.size < limit; i--) {
			const e = this.#entries[i]!;
			if (!e.sessionId) continue;
			if (sessionIds && !sessionIds.has(e.sessionId)) continue;
			if (out.has(e.sessionId)) continue;
			if (terms.every(t => e.prompt.toLowerCase().includes(t))) {
				out.set(e.sessionId, e.prompt.slice(0, 140));
			}
		}
		return out;
	}

	close(): void {
		void flushOmpStores();
	}
}
