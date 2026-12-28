import * as types from "./node-util-types";

export { types };
export const TextEncoder = globalThis.TextEncoder;
export const TextDecoder = globalThis.TextDecoder;

export function promisify<T extends (...args: any[]) => any>(fn: T): (...args: any[]) => Promise<any> {
	return (...args: any[]) =>
		new Promise((resolve, reject) => {
			fn(...args, (err: unknown, result: unknown) => {
				if (err) reject(err);
				else resolve(result);
			});
		});
}

export function inspect(value: unknown): string {
	if (typeof value === "string") return value;
	if (value instanceof Error) return value.stack || value.message;
	try {
		return JSON.stringify(value);
	} catch {
		return String(value);
	}
}

export function format(...args: unknown[]): string {
	return args.map(a => inspect(a)).join(" ");
}

export function stripVTControlCharacters(str: string): string {
	return str.replace(/\x1b\[[0-9;]*[A-Za-z]/g, "");
}

export function parseEnv(content: string): Record<string, string> {
	const out: Record<string, string> = {};
	for (const line of content.split(/\r?\n/)) {
		const trimmed = line.trim();
		if (!trimmed || trimmed.startsWith("#")) continue;
		const eq = trimmed.indexOf("=");
		if (eq <= 0) continue;
		const key = trimmed.slice(0, eq).trim();
		let val = trimmed.slice(eq + 1).trim();
		if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
			val = val.slice(1, -1);
		}
		out[key] = val;
	}
	return out;
}

export function parseArgs(): { values: Record<string, unknown>; positionals: string[] } {
	return { values: {}, positionals: [] };
}

export default { types, TextEncoder, TextDecoder, promisify, inspect, format, stripVTControlCharacters, parseEnv, parseArgs };
