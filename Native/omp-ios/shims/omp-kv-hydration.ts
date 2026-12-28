import { hydrateAgentStorage, type AgentStorageHydratePayload } from "./agent-storage-shim";
import { hydrateHistoryStorage, type HistoryEntry } from "./history-storage-shim";
import { flushOmpStores, setOmpStoreTransport, type OmpStoreTransport } from "./omp-kv-transport";
import { hydrateSessionIndex, type SessionIndexHydratePayload, type SessionRecap } from "./session-index-shim";

export type OmpKVFlatNamespaceMap = Record<string, string>;

export interface OmpKVHydratePayload {
	agent?: AgentStorageHydratePayload | OmpKVFlatNamespaceMap;
	history?: HistoryEntry[] | OmpKVFlatNamespaceMap;
	sessionIndex?: SessionIndexHydratePayload | OmpKVFlatNamespaceMap;
	[namespace: string]: unknown;
}

function isPlainObject(val: unknown): val is Record<string, unknown> {
	return Boolean(val) && typeof val === "object" && !Array.isArray(val);
}

function parseJsonValue(raw: unknown): unknown {
	if (typeof raw !== "string") return raw;
	try {
		return JSON.parse(raw);
	} catch {
		return raw;
	}
}

function decodeAgentNamespace(raw: AgentStorageHydratePayload | OmpKVFlatNamespaceMap): AgentStorageHydratePayload {
	const out: AgentStorageHydratePayload = {};
	for (const [k, rawVal] of Object.entries(raw)) {
		if (k === "settings") {
			const parsed = parseJsonValue(rawVal);
			if (parsed === null || isPlainObject(parsed)) {
				out.settings = parsed as Record<string, unknown> | null;
			}
			continue;
		}
		if (k === "modelUsage") {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.modelUsage = { ...(out.modelUsage ?? {}), ...(parsed as Record<string, number>) };
			}
			continue;
		}
		if (k === "usage") {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.usage = { ...(out.usage ?? {}), ...(parsed as AgentStorageHydratePayload["usage"]) };
			}
			continue;
		}
		if (k === "modelPerf") {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.modelPerf = { ...(out.modelPerf ?? {}), ...(parsed as AgentStorageHydratePayload["modelPerf"]) };
			}
			continue;
		}
		if (k === "notices") {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.notices = { ...(out.notices ?? {}), ...(parsed as Record<string, number>) };
			}
			continue;
		}
		if (k === "cache") {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.cache = { ...(out.cache ?? {}), ...(parsed as AgentStorageHydratePayload["cache"]) };
			}
			continue;
		}
		if (k.startsWith("modelUsage:")) {
			const parsed = parseJsonValue(rawVal);
			if (typeof parsed === "number" && Number.isFinite(parsed)) {
				out.modelUsage ??= {};
				out.modelUsage[k.slice("modelUsage:".length)] = parsed;
			}
			continue;
		}
		if (k.startsWith("usage:command:")) {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.usage ??= {};
				out.usage.command ??= {};
				out.usage.command[k.slice("usage:command:".length)] = parsed as any;
			}
			continue;
		}
		if (k.startsWith("usage:hint:")) {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.usage ??= {};
				out.usage.hint ??= {};
				out.usage.hint[k.slice("usage:hint:".length)] = parsed as any;
			}
			continue;
		}
		if (k.startsWith("modelPerf:")) {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				out.modelPerf ??= {};
				out.modelPerf[k.slice("modelPerf:".length)] = parsed as any;
			}
			continue;
		}
		if (k.startsWith("notice:")) {
			const parsed = parseJsonValue(rawVal);
			if (typeof parsed === "number" && Number.isFinite(parsed)) {
				out.notices ??= {};
				out.notices[k.slice("notice:".length)] = parsed;
			}
			continue;
		}
		if (k.startsWith("cache:")) {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed) && typeof parsed.value === "string" && typeof parsed.expiresAtSec === "number") {
				out.cache ??= {};
				out.cache[k.slice("cache:".length)] = {
					value: parsed.value,
					expiresAtSec: parsed.expiresAtSec,
				};
			}
		}
	}
	return out;
}

function decodeHistoryNamespace(raw: HistoryEntry[] | OmpKVFlatNamespaceMap): HistoryEntry[] {
	if (Array.isArray(raw)) {
		return raw;
	}
	const entries: HistoryEntry[] = [];
	for (const [k, rawVal] of Object.entries(raw)) {
		const parsed = parseJsonValue(rawVal);
		if (!isPlainObject(parsed) || typeof parsed.prompt !== "string") continue;
		const idFromKey = k.startsWith("entry:") ? Number(k.slice("entry:".length)) : Number.NaN;
		const id = typeof parsed.id === "number" && Number.isFinite(parsed.id) ? parsed.id : idFromKey;
		if (!Number.isFinite(id)) continue;
		entries.push({
			id,
			prompt: parsed.prompt,
			created_at: typeof parsed.created_at === "number" ? parsed.created_at : 0,
			cwd: typeof parsed.cwd === "string" ? parsed.cwd : undefined,
			sessionId: typeof parsed.sessionId === "string" ? parsed.sessionId : undefined,
			useCount: typeof parsed.useCount === "number" ? parsed.useCount : 1,
		});
	}
	entries.sort((a, b) => a.id - b.id);
	return entries;
}

function decodeSessionIndexNamespace(
	raw: SessionIndexHydratePayload | OmpKVFlatNamespaceMap,
): SessionIndexHydratePayload {
	const titles: Record<string, string> = {};
	const recaps: SessionRecap[] = [];
	let hasTitles = false;
	let hasRecaps = false;

	for (const [k, rawVal] of Object.entries(raw)) {
		if (k === "titles") {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed)) {
				hasTitles = true;
				for (const [id, title] of Object.entries(parsed)) {
					if (typeof title === "string") titles[id] = title;
				}
			}
			continue;
		}
		if (k === "recaps") {
			const parsed = parseJsonValue(rawVal);
			if (Array.isArray(parsed)) {
				hasRecaps = true;
				for (const item of parsed) {
					if (isPlainObject(item) && typeof item.sessionId === "string" && typeof item.recap === "string") {
						recaps.push({
							sessionId: item.sessionId,
							cwd: typeof item.cwd === "string" ? item.cwd : "",
							recap: item.recap,
							createdAt: typeof item.createdAt === "number" ? item.createdAt : 0,
						});
					}
				}
			}
			continue;
		}
		if (k.startsWith("title:")) {
			const sessionId = k.slice("title:".length);
			const parsed = parseJsonValue(rawVal);
			if (typeof parsed === "string") {
				hasTitles = true;
				titles[sessionId] = parsed;
			}
			continue;
		}
		if (k.startsWith("recap:")) {
			const parsed = parseJsonValue(rawVal);
			if (isPlainObject(parsed) && typeof parsed.sessionId === "string" && typeof parsed.recap === "string") {
				hasRecaps = true;
				recaps.push({
					sessionId: parsed.sessionId,
					cwd: typeof parsed.cwd === "string" ? parsed.cwd : "",
					recap: parsed.recap,
					createdAt: typeof parsed.createdAt === "number" ? parsed.createdAt : 0,
				});
			}
		}
	}

	return {
		...(hasTitles ? { titles } : {}),
		...(hasRecaps ? { recaps } : {}),
	};
}

export function hydrateOmpKV(payload: OmpKVHydratePayload): void {
	if (!payload || typeof payload !== "object") return;
	if (payload.agent && isPlainObject(payload.agent)) {
		hydrateAgentStorage(decodeAgentNamespace(payload.agent as AgentStorageHydratePayload | OmpKVFlatNamespaceMap));
	}
	if (payload.history && (Array.isArray(payload.history) || isPlainObject(payload.history))) {
		hydrateHistoryStorage(decodeHistoryNamespace(payload.history as HistoryEntry[] | OmpKVFlatNamespaceMap));
	}
	if (payload.sessionIndex && isPlainObject(payload.sessionIndex)) {
		hydrateSessionIndex(
			decodeSessionIndexNamespace(payload.sessionIndex as SessionIndexHydratePayload | OmpKVFlatNamespaceMap),
		);
	}
}

export { flushOmpStores, setOmpStoreTransport, type OmpStoreTransport };
