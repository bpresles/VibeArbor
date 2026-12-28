import * as upstream from "../../vendor/oh-my-pi/packages/natives/native/browser.js";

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
