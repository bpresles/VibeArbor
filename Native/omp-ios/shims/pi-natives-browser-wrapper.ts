import * as upstream from "../../vendor/oh-my-pi/packages/natives/native/browser.js";
import { vfsStore } from "../src/vfs-store";

export * from "../../vendor/oh-my-pi/packages/natives/native/browser.js";

let pendingJamoOverride: number | null = null;

export function setHangulCompatJamoWidthOverride(value: number): void {
	if (upstream.isWasmLoaded()) {
		upstream.setHangulCompatJamoWidthOverride(value);
	} else {
		pendingJamoOverride = value;
	}
}

export async function initWasm(source?: unknown) {
	const bindings = await upstream.initWasm(source as any);
	if (pendingJamoOverride !== null) {
		try {
			upstream.setHangulCompatJamoWidthOverride(pendingJamoOverride);
		} catch {
			// Ignore if unavailable in this wasm build.
		}
		pendingJamoOverride = null;
	}
	return bindings;
}

export const initNativeWasm = initWasm;

/**
 * No-op on iPadOS WKWebView: compiling 100+ unused `syntect`/`two-face`
 * grammars on startup spikes `WebKit Malloc` by ~250 MB. Real code blocks
 * compile their language grammar lazily via `highlightCode(...)` on demand.
 */
export async function warmHighlighter(): Promise<undefined> {
	return undefined;
}

function approxTokens(text: unknown): number {
	if (typeof text !== "string" || !text) return 0;
	return Math.max(1, Math.ceil(text.length / 4));
}

/**
 * Pure-JS fallback for `MessageCounter` when the native Rust `tokenizers` crate
 * is omitted from the `wasm32-wasip1` target.
 */
export class MessageCounter {
	#options: Record<string, any>;
	constructor(options: Record<string, any> = {}) {
		this.#options = options;
	}
	count(message: Record<string, any>): number {
		if (!message || typeof message !== "object") return 0;
		let total = 4; // framing overhead estimate
		const content = message.content;
		if (typeof content === "string") {
			total += approxTokens(content);
		} else if (Array.isArray(content)) {
			for (const block of content) {
				if (!block || typeof block !== "object") continue;
				if (block.type === "text") total += approxTokens(block.text);
				else if (block.type === "toolCall") {
					total += approxTokens(block.name) + approxTokens(JSON.stringify(block.arguments ?? {}));
				} else if (block.type === "thinking") {
					total += approxTokens(block.thinking ?? block.text);
				} else if (block.type === "image" && typeof this.#options.image === "function") {
					total += Number(this.#options.image(block) || 0);
				}
			}
		}
		if (typeof message.summary === "string") total += approxTokens(message.summary);
		if (typeof message.command === "string") total += approxTokens(message.command);
		if (typeof message.output === "string") total += approxTokens(message.output);
		return total;
	}
}

export function countTokens(text: string): number {
	try {
		return upstream.countTokens(text);
	} catch {
		return approxTokens(text);
	}
}

const FALLBACK_EDIT_ERROR_KINDS = [
	"unseen_lines",
	"stale_tag",
	"parse",
	"ambiguous",
	"no_match",
	"invalid_range",
	"duplicate_line",
	"file_missing",
];

export function editErrorKinds(): string[] {
	if (upstream.isWasmLoaded()) {
		try {
			return upstream.editErrorKinds();
		} catch {
			// Fall through to static list if unavailable in wasm build.
		}
	}
	return FALLBACK_EDIT_ERROR_KINDS;
}

export function macOSSpellCheckerAvailable(): boolean { return false; }
export function macOSAutocorrectWord(): null { return null; }
export function macOSCheckSpelling(): unknown[] { return []; }
export function macOSSpellingGuesses(): string[] { return []; }
export function macOSFrontApp(): null { return null; }
export function isolateThreadStartsFromConsole(): boolean { return true; }
export function listAudioDevices(): { inputs: unknown[]; outputs: unknown[] } { return { inputs: [], outputs: [] }; }

function subsequenceScore(queryLower: string, targetLower: string): number {
	if (!queryLower) return 1;
	if (targetLower.startsWith(queryLower)) return 200 - targetLower.length;
	if (targetLower.includes(queryLower)) return 100 - targetLower.length;
	let qi = 0;
	let score = 0;
	let lastMatch = -2;
	for (let ti = 0; ti < targetLower.length && qi < queryLower.length; ti++) {
		if (targetLower[ti] === queryLower[qi]) {
			score += ti === lastMatch + 1 ? 5 : 1;
			lastMatch = ti;
			qi++;
		}
	}
	return qi === queryLower.length ? score : -1;
}

export async function fuzzyFind(options: {
	query: string;
	path: string;
	hidden?: boolean;
	maxResults?: number;
}): Promise<{ matches: Array<{ path: string; isDirectory: boolean; score: number }>; totalMatches: number }> {
	const root = vfsStore.resolvePath(options.path || "/workspace");
	const queryLower = (options.query ?? "").toLowerCase();
	const includeHidden = options.hidden === true;
	const maxResults = options.maxResults ?? 100;
	const matches: Array<{ path: string; isDirectory: boolean; score: number }> = [];

	const walk = (dir: string, relPrefix: string) => {
		let entries: Array<{ name: string; isDirectory(): boolean }>;
		try {
			entries = vfsStore.readdirSync(dir, { withFileTypes: true }) as Array<{ name: string; isDirectory(): boolean }>;
		} catch {
			return;
		}
		for (const entry of entries) {
			if (!entry?.name) continue;
			if (entry.name === ".git" || (!includeHidden && entry.name.startsWith("."))) continue;
			const rel = relPrefix ? `${relPrefix}/${entry.name}` : entry.name;
			const isDir = Boolean(entry.isDirectory?.());
			const score = subsequenceScore(queryLower, rel.toLowerCase());
			if (score >= 0) {
				matches.push({ path: isDir ? `${rel}/` : rel, isDirectory: isDir, score });
			}
			if (isDir) {
				walk(dir === "/" ? `/${entry.name}` : `${dir}/${entry.name}`, rel);
			}
		}
	};

	walk(root, "");
	matches.sort((a, b) => b.score - a.score || a.path.localeCompare(b.path));
	return {
		matches: matches.slice(0, maxResults),
		totalMatches: matches.length,
	};
}
