import { vfsStore } from "../src/vfs-store";
import { enqueueOmpStoreOp } from "./omp-kv-transport";

export interface SessionRecap {
	sessionId: string;
	cwd: string;
	recap: string;
	createdAt: number;
}

export interface SessionRecapQuery {
	sessionIds?: readonly string[];
	cwd?: string;
	window?: { since?: number; until?: number };
	limit?: number;
}

export interface SessionIndexHydratePayload {
	titles?: Record<string, string>;
	recaps?: SessionRecap[];
}

const sessionTitles = new Map<string, string>();
const sessionRecaps: SessionRecap[] = [];
const predictionOffers = new Map<number, { sessionPath: string; sessionId: string; turnId: string; text: string }>();
const predictionAccepts = new Set<number>();
let nextOfferId = 1;
let nextRecapSeq = 1;

function recapDedupeKey(r: SessionRecap): string {
	return `${r.sessionId}\u0000${r.createdAt}\u0000${r.cwd}\u0000${r.recap}`;
}

export function hydrateSessionIndex(payload: SessionIndexHydratePayload): void {
	if (payload.titles) {
		for (const [id, title] of Object.entries(payload.titles)) {
			sessionTitles.set(id, title);
		}
	}
	if (payload.recaps) {
		sessionRecaps.length = 0;
		const seen = new Set<string>();
		for (const recap of payload.recaps) {
			const copy = { ...recap };
			const key = recapDedupeKey(copy);
			if (seen.has(key)) continue;
			seen.add(key);
			sessionRecaps.push(copy);
		}
	}
}

export function resetSessionIndexForTest(): void {
	sessionTitles.clear();
	sessionRecaps.length = 0;
	predictionOffers.clear();
	predictionAccepts.clear();
	nextOfferId = 1;
	nextRecapSeq = 1;
}

export function recordSessionTitle(sessionId: string, title: string): void {
	sessionTitles.set(sessionId, title);
	enqueueOmpStoreOp({ type: "ompStore.set", store: "sessionIndex", key: `title:${sessionId}`, value: title });
}

export function recordSessionTitles(titles: ReadonlyMap<string, string>): void {
	for (const [sessionId, title] of titles.entries()) {
		recordSessionTitle(sessionId, title);
	}
}

export function listSessionTitles(): Map<string, string> {
	return new Map(sessionTitles);
}

export function lookupSessionTitle(sessionId: string): string | undefined {
	return sessionTitles.get(sessionId);
}

export function recordSessionRecap(sessionId: string, cwd: string, recap: string, _journalPath?: string): void {
	const entry: SessionRecap = {
		sessionId,
		cwd,
		recap,
		createdAt: Math.floor(Date.now() / 1000),
	};
	sessionRecaps.push(entry);
	enqueueOmpStoreOp({
		type: "ompStore.set",
		store: "sessionIndex",
		key: `recap:${sessionId}:${Date.now()}:${nextRecapSeq++}`,
		value: entry,
	});
}

export function recordPredictionOffers(
	sessionPath: string,
	sessionId: string,
	turnId: string,
	choices: readonly string[],
): number[] | undefined {
	const ids: number[] = [];
	for (const text of choices) {
		const id = nextOfferId++;
		predictionOffers.set(id, { sessionPath, sessionId, turnId, text });
		ids.push(id);
	}
	return ids;
}

export function recordPredictionAcceptance(offerId: number): void {
	if (predictionOffers.has(offerId)) {
		predictionAccepts.add(offerId);
	}
}

export function readPredictionCounts(): { offered: number; accepted: number } {
	return { offered: predictionOffers.size, accepted: predictionAccepts.size };
}

export function listSessionRecaps(query: SessionRecapQuery = {}, _journalPath?: string): SessionRecap[] {
	if (query.sessionIds?.length === 0) return [];
	const idSet = query.sessionIds ? new Set(query.sessionIds) : null;
	const filtered = sessionRecaps.filter(r => {
		if (idSet && !idSet.has(r.sessionId)) return false;
		if (query.cwd !== undefined && r.cwd !== query.cwd) return false;
		const ms = r.createdAt * 1000;
		if (query.window?.since !== undefined && ms < query.window.since) return false;
		if (query.window?.until !== undefined && ms >= query.window.until) return false;
		return true;
	});
	filtered.sort((a, b) => b.createdAt - a.createdAt);
	return query.limit !== undefined ? filtered.slice(0, query.limit) : filtered;
}

export function closeSessionIndex(): void {}

export function salvageSessionIndex(): { titles: number; recaps: number; predictionOffers: number; predictionAccepts: number } {
	return { titles: 0, recaps: 0, predictionOffers: 0, predictionAccepts: 0 };
}

/** Sync metadata from a JSONL session file in VFS into the session title index. */
export function syncSessionIndexFromJsonl(filePath: string): { sessionId?: string; title?: string } {
	if (!vfsStore.existsSync(filePath)) return {};
	const text = String(vfsStore.readFileSync(filePath, "utf8"));
	let sessionId: string | undefined;
	let title: string | undefined;
	for (const line of text.split(/\r?\n/)) {
		if (!line.trim()) continue;
		try {
			const parsed = JSON.parse(line) as Record<string, unknown>;
			if (parsed.type === "session" && typeof parsed.id === "string") {
				sessionId = parsed.id;
				if (typeof parsed.title === "string") title = parsed.title;
			} else if (
				(parsed.type === "session_title" || parsed.type === "title_change") &&
				typeof parsed.title === "string"
			) {
				title = parsed.title;
			} else if (parsed.type === "session_info" && typeof parsed.name === "string") {
				title = parsed.name;
			}
		} catch {
			// Skip malformed lines.
		}
	}
	if (sessionId && title) {
		recordSessionTitle(sessionId, title);
	}
	return { sessionId, title };
}

export const SessionIndex = {
	recordSessionTitle,
	recordSessionTitles,
	listSessionTitles,
	lookupSessionTitle,
	recordSessionRecap,
	listSessionRecaps,
	recordPredictionOffers,
	recordPredictionAcceptance,
	readPredictionCounts,
	closeSessionIndex,
	salvageSessionIndex,
	syncSessionIndexFromJsonl,
	hydrateSessionIndex,
	resetSessionIndexForTest,
};
