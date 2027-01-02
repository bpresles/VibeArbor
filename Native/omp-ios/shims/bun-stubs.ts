// Safe browser/iOS stubs for Bun-only and desktop-only builtins (Guideline 2.5.2 compliant).
import * as YAMLImpl from "../../vendor/oh-my-pi/node_modules/yaml/browser/index.js";
import { fallbackCryptoHasher, fallbackHash, fallbackSHA1, fallbackSHA256 } from "../../vendor/oh-my-pi/packages/utils/src/bun/crypto";
import { vfsStore, type VfsDirent } from "../src/vfs-store";
import { Buffer } from "./node-buffer";
import * as path from "./node-path";

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

// ── bun:jsc (JSON-backed serialize/deserialize for model-registry.ts & discovery-cache.ts) ──
export function serialize(value: unknown, _options?: { binaryType?: string }): Buffer {
	const encoded = JSON.stringify(value === undefined ? null : value);
	return Buffer.from(encoded, "utf8");
}

export function deserialize(value: ArrayBufferLike | ArrayBufferView): unknown {
	const bytes =
		value instanceof Uint8Array
			? value
			: ArrayBuffer.isView(value)
				? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
				: new Uint8Array(value);
	return JSON.parse(textDecoder.decode(bytes));
}

export function memoryUsage(): Record<string, number> {
	return { rss: 0, heapTotal: 0, heapUsed: 0, external: 0, arrayBuffers: 0 };
}
export function heapStats(): Record<string, unknown> {
	return { objectTypeCounts: {}, objectTypeKB: {}, ...memoryUsage() };
}
export function jscDescribe(): string { return ""; }
export function startRemoteDebugger(): void {}
export function profile(fn?: () => unknown) { if (typeof fn === "function") { try { return fn(); } catch { return null; } } return null; }
export function samplingProfilerStackTraces() { return { traces: [] }; }
export function startSamplingProfiler() {}
export function estimateShallowMemoryUsageOf() { return 0; }

// ── bun:ffi ──
export function dlopen() { throw new Error("bun:ffi is disabled on iPadOS"); }
export const FFIType = {};
export function ptr() { throw new Error("bun:ffi is disabled on iPadOS"); }

// ── bun:sqlite (throws explicit error for unstubbed callers) ──
export class Database {
	constructor() { throw new Error("bun:sqlite is unavailable in this runtime"); }
}
export class Statement {}
export const constants = {};

// ── node:assert / node:assert/strict ──
export function ok(value: unknown, message?: string): asserts value {
	if (!value) throw new Error(message || "Assertion failed");
}
export function equal(a: unknown, b: unknown, message?: string): void {
	if (a !== b) throw new Error(message || `Expected ${String(a)} === ${String(b)}`);
}
export function strictEqual(a: unknown, b: unknown, message?: string): void { equal(a, b, message); }
export function deepStrictEqual(a: unknown, b: unknown, message?: string): void {
	if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(message || "deepStrictEqual failed");
}
export function fail(message?: string): never { throw new Error(message || "Assertion failed"); }

// ── node:module ──
export function createRequire() { return () => { throw new Error("node:module createRequire is disabled on iPadOS"); }; }
export function isBuiltin(id: string): boolean {
	return id.startsWith("node:") || id.startsWith("bun:");
}
export const builtinModules: string[] = [];

// ── node:worker_threads ──
export class Worker { constructor() { throw new Error("worker_threads is disabled on iPadOS"); } }
export class MessageChannel {
	port1 = { postMessage() {}, close() {}, on() { return this; }, off() { return this; }, unref() {} };
	port2 = { postMessage() {}, close() {}, on() { return this; }, off() { return this; }, unref() {} };
}
export class MessagePort {}
export function receiveMessageOnPort() { return undefined; }
export const isMainThread = true;
export const parentPort = null;
export const workerData = null;

// ── node:child_process ──
function cpDisabled(op: string): never {
	throw new Error(`node:child_process.${op} is disabled on iPadOS`);
}
export function spawn() { return cpDisabled("spawn"); }
export function spawnSync() { return cpDisabled("spawnSync"); }
export function exec() { return cpDisabled("exec"); }
export function execSync() { return cpDisabled("execSync"); }
export function execFile() { return cpDisabled("execFile"); }
export function execFileSync() { return cpDisabled("execFileSync"); }
export function fork() { return cpDisabled("fork"); }

// ── node:vm / node:v8 / node:inspector ──
export function createContext(ctx: Record<string, unknown> = {}) { return ctx; }
export function runInContext(): never { throw new Error("node:vm is disabled on iPadOS"); }
export function runInNewContext(): never { throw new Error("node:vm is disabled on iPadOS"); }
export function runInThisContext(): never { throw new Error("node:vm is disabled on iPadOS"); }
export class Script { constructor() { throw new Error("node:vm is disabled on iPadOS"); } }
export function getHeapStatistics() { return { total_heap_size: 0, used_heap_size: 0, heap_size_limit: 0 }; }
export class Session { connect() {} disconnect() {} post() {} }
export function open() {}
export function close() {}

// ── node:readline & node:readline/promises ──
export function createInterface() {
	return {
		on() { return this; },
		once() { return this; },
		close() {},
		question(_q: string, cb?: (ans: string) => void) { if (cb) cb(""); return Promise.resolve(""); },
		[Symbol.asyncIterator]: async function* () {},
	};
}
export function emitKeypressEvents() {}

// ── node:stream & node:stream/promises ──
export class Readable {
	on() { return this; }
	once() { return this; }
	pipe(dest: any) { return dest; }
	destroy() {}
	static from() { return new Readable(); }
}
export class Writable {
	write() { return true; }
	end() {}
	on() { return this; }
	destroy() {}
}
export class PassThrough extends Readable {}
export class Transform extends Readable {}
export async function pipeline(..._streams: unknown[]): Promise<void> {}

// ── node:zlib ──
export function gzip(_buf: unknown, cb?: Function) { if (cb) cb(new Error("zlib disabled")); }
export function gunzip(_buf: unknown, cb?: Function) { if (cb) cb(new Error("zlib disabled")); }
export function gzipSync(buf: Uint8Array): Uint8Array { return buf; }
export function gunzipSync(buf: Uint8Array): Uint8Array { return buf; }
export function brotliDecompressSync(buf: Uint8Array): Uint8Array { return buf; }
export function zstdCompressSync(buf: Uint8Array): Uint8Array { return buf; }
export function zstdDecompressSync(buf: Uint8Array): Uint8Array { return buf; }
export function zstdCompress(_buf: unknown, _opts?: unknown, cb?: Function) { const fn = typeof _opts === "function" ? _opts : cb; if (fn) fn(new Error("zlib disabled")); }
export function zstdDecompress(_buf: unknown, _opts?: unknown, cb?: Function) { const fn = typeof _opts === "function" ? _opts : cb; if (fn) fn(new Error("zlib disabled")); }
export function createGzip() { return new Transform(); }
export function createGunzip() { return new Transform(); }
export function createInflate() { return new Transform(); }
export function createBrotliDecompress() { return new Transform(); }
export function createZstdCompress() { return new Transform(); }
export function createZstdDecompress() { return new Transform(); }

// ── node:net / tls / http / https / http2 ──
export function connect() { throw new Error("node:tls/net is disabled on iPadOS"); }
export function createConnection() { throw new Error("node:net.createConnection is disabled on iPadOS"); }
export function createServer() { throw new Error("node:net/http server is disabled on iPadOS"); }
export function request() { throw new Error("node:http(s) request is disabled on iPadOS (use fetch)"); }
export function get() { throw new Error("node:http(s) get is disabled on iPadOS (use fetch)"); }
export class Agent {}
export const DEFAULT_CIPHERS = "";
export const rootCertificates: string[] = [];
export function getCACertificates(): string[] { return []; }

// ── @opentelemetry/* ──
const noopSpan = {
	end() {},
	setAttribute() { return noopSpan; },
	setAttributes() { return noopSpan; },
	setStatus() { return noopSpan; },
	recordException() {},
	addEvent() { return noopSpan; },
	spanContext() { return { traceId: "", spanId: "", traceFlags: 0 }; },
	isRecording() { return false; },
};
const noopTracer = {
	startSpan: () => noopSpan,
	startActiveSpan: (_n: string, ...args: any[]) => {
		const fn = typeof args[args.length - 1] === "function" ? args[args.length - 1] : undefined;
		return fn ? fn(noopSpan) : noopSpan;
	},
};
const noopMetric = { add() {}, record() {} };
const noopMeter = {
	createCounter: () => noopMetric,
	createUpDownCounter: () => noopMetric,
	createHistogram: () => noopMetric,
	createObservableGauge: () => ({ addCallback() {}, removeCallback() {} }),
};
export const trace = {
	getTracer: () => noopTracer,
	getTracerProvider: () => ({ getTracer: () => noopTracer }),
	getActiveSpan: () => undefined,
	setSpan: (_ctx: unknown) => ({}),
	setGlobalTracerProvider: () => {},
};
export const metrics = {
	getMeter: () => noopMeter,
	getMeterProvider: () => ({ getMeter: () => noopMeter }),
	setGlobalMeterProvider: () => {},
};
export const context = { active: () => ({}), with: (_ctx: unknown, fn: () => unknown) => fn() };
export const propagation = { inject() {}, extract: (c: unknown) => c };
export const SpanStatusCode = { OK: 1, ERROR: 2, UNSET: 0 };
export const SpanKind = { INTERNAL: 0, SERVER: 1, CLIENT: 2, PRODUCER: 3, CONSUMER: 4 };
export const SeverityNumber = { TRACE: 1, DEBUG: 5, INFO: 9, WARN: 13, ERROR: 17, FATAL: 21 };
export const logs = {
	getLogger: () => ({ emit() {} }),
	setGlobalLoggerProvider: () => {},
};
export class OTLPTraceExporter {}
export class OTLPMetricExporter {}
export class OTLPLogExporter {}
export class NodeTracerProvider { register() {} shutdown() { return Promise.resolve(); } }
export class TracerProvider { register() {} addSpanProcessor() {} shutdown() { return Promise.resolve(); } forceFlush() { return Promise.resolve(); } }
export class MeterProvider { addMetricReader() {} shutdown() { return Promise.resolve(); } forceFlush() { return Promise.resolve(); } }
export class LoggerProvider { addLogRecordProcessor() {} shutdown() { return Promise.resolve(); } forceFlush() { return Promise.resolve(); } }
export class BatchSpanProcessor {}
export class BatchLogRecordProcessor {}
export class PeriodicExportingMetricReader {}
export class AsyncHooksContextManager { enable() { return this; } disable() { return this; } }
export class AsyncLocalStorageContextManager { enable() { return this; } disable() { return this; } }
export function resourceFromAttributes(attrs: Record<string, unknown> = {}) { return { attributes: attrs, merge: (other: any) => other }; }
export function detectResources() { return resourceFromAttributes(); }
export const envDetector = {};

// ── bun YAML / JSONC / Crypto / VFS file ──
export const YAML = {
	parse: (s: string) => YAMLImpl.parse(s),
	stringify: (v: unknown, _replacer?: unknown, space: number = 2) =>
		YAMLImpl.stringify(v, null, { indent: typeof space === "number" ? space : 2 }),
};

export function parseJSONC(input: string): unknown {
	let out = "";
	let inString = false;
	let escaped = false;
	let i = 0;
	while (i < input.length) {
		const ch = input[i]!;
		const next = input[i + 1];
		if (inString) {
			out += ch;
			if (escaped) escaped = false;
			else if (ch === "\\") escaped = true;
			else if (ch === "\"") inString = false;
			i++;
			continue;
		}
		if (ch === "\"") {
			inString = true;
			out += ch;
			i++;
			continue;
		}
		if (ch === "/" && next === "/") {
			i += 2;
			while (i < input.length && input[i] !== "\n") i++;
			continue;
		}
		if (ch === "/" && next === "*") {
			i += 2;
			while (i < input.length && !(input[i] === "*" && input[i + 1] === "/")) i++;
			i += 2;
			continue;
		}
		out += ch;
		i++;
	}
	// Strip trailing commas outside strings
	const cleaned = out.replace(/,\s*([\]}])/g, "$1");
	return JSON.parse(cleaned);
}

export const JSONC = {
	parse: parseJSONC,
};

export interface JsonlParseChunkResult {
	values: unknown[];
	read: number;
	done: boolean;
	error: SyntaxError | null;
}

function isJsonlWhitespace(code: number): boolean {
	return code === 0x20 || code === 0x09 || code === 0x0a || code === 0x0d;
}

function toJsonlInput(input: string | Uint8Array | ArrayBuffer | ArrayBufferView): {
	isBytes: boolean;
	str: string;
	bytes: Uint8Array;
	length: number;
} {
	if (typeof input === "string") {
		return { isBytes: false, str: input, bytes: new Uint8Array(0), length: input.length };
	}
	let bytes: Uint8Array;
	if (input instanceof Uint8Array) {
		bytes = input;
	} else if (input instanceof ArrayBuffer) {
		bytes = new Uint8Array(input);
	} else {
		bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
	}
	return { isBytes: true, str: "", bytes, length: bytes.length };
}

export function parseJsonlChunk(
	input: string | Uint8Array | ArrayBuffer | ArrayBufferView,
	start = 0,
	end?: number,
): JsonlParseChunkResult {
	const { isBytes, str, bytes, length } = toJsonlInput(input);
	const at = isBytes ? (i: number) => bytes[i]! : (i: number) => str.charCodeAt(i);
	const s = Math.max(0, Math.min(Math.trunc(start), length));
	const e = end === undefined ? length : Math.max(s, Math.min(Math.trunc(end), length));
	const values: unknown[] = [];
	let read = s;
	let cursor = s;
	let needNewline = false;

	while (cursor < e) {
		let sawNewline = false;
		let i = cursor;
		while (i < e && isJsonlWhitespace(at(i))) {
			if (at(i) === 0x0a) sawNewline = true;
			i++;
		}
		if (i >= e) {
			return { values, read, done: true, error: null };
		}
		if (needNewline && !sawNewline) {
			return { values, read, done: false, error: new SyntaxError("Failed to parse JSONL") };
		}

		const first = at(i);
		let tokEnd = -1;
		let isPrimitive = false;
		let reachedEnd = false;

		if (first === 0x7b || first === 0x5b) {
			let depth = 0;
			let inString = false;
			let escaped = false;
			for (let j = i; j < e; j++) {
				const c = at(j);
				if (inString) {
					if (escaped) escaped = false;
					else if (c === 0x5c) escaped = true;
					else if (c === 0x22) inString = false;
					continue;
				}
				if (c === 0x22) inString = true;
				else if (c === 0x7b || c === 0x5b) depth++;
				else if (c === 0x7d || c === 0x5d) {
					depth--;
					if (depth === 0) {
						tokEnd = j + 1;
						break;
					}
				}
			}
			if (tokEnd === -1) {
				return { values, read, done: false, error: null };
			}
		} else if (first === 0x22) {
			let escaped = false;
			for (let j = i + 1; j < e; j++) {
				const c = at(j);
				if (escaped) escaped = false;
				else if (c === 0x5c) escaped = true;
				else if (c === 0x22) {
					tokEnd = j + 1;
					break;
				}
			}
			if (tokEnd === -1) {
				return { values, read, done: false, error: null };
			}
		} else {
			isPrimitive = true;
			let j = i;
			while (j < e && !isJsonlWhitespace(at(j))) j++;
			tokEnd = j;
			reachedEnd = j === e;
		}

		const slice = isBytes ? textDecoder.decode(bytes.subarray(i, tokEnd)) : str.slice(i, tokEnd);
		try {
			values.push(JSON.parse(slice));
			read = tokEnd;
			cursor = tokEnd;
			needNewline = true;
		} catch {
			if (isPrimitive && reachedEnd) {
				return { values, read, done: false, error: null };
			}
			return { values, read, done: false, error: new SyntaxError("Failed to parse JSONL") };
		}
	}

	return { values, read, done: true, error: null };
}

export function parseJsonl(input: string | Uint8Array | ArrayBuffer | ArrayBufferView): unknown[] {
	const { values, error, done } = parseJsonlChunk(input);
	if (error) throw error;
	if (!done) throw new SyntaxError("Failed to parse JSONL");
	return values;
}

export const JSONL = {
	parse: parseJsonl,
	parseChunk: parseJsonlChunk,
};

export const CryptoHasher = fallbackCryptoHasher;
export const SHA256 = fallbackSHA256;
export const SHA1 = fallbackSHA1;

export function $() { throw new Error("Bun shell $ is disabled on iPadOS"); }
export class Cookie {}
export class CookieMap {}

export function file(filePath: string) {
	return {
		get size(): number {
			try {
				return Number(vfsStore.statSync(filePath)?.size ?? 0);
			} catch {
				return 0;
			}
		},
		exists: async () => vfsStore.existsSync(filePath),
		text: async () => {
			await vfsStore.ensureFileLoadedAsync(filePath);
			return String(vfsStore.readFileSync(filePath, "utf8"));
		},
		json: async () => {
			await vfsStore.ensureFileLoadedAsync(filePath);
			return JSON.parse(String(vfsStore.readFileSync(filePath, "utf8")));
		},
		bytes: async () => {
			await vfsStore.ensureFileLoadedAsync(filePath);
			return new Uint8Array(vfsStore.readFileSync(filePath) as Uint8Array);
		},
		arrayBuffer: async () => {
			await vfsStore.ensureFileLoadedAsync(filePath);
			const b = vfsStore.readFileSync(filePath) as Uint8Array;
			return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
		},
		writer(_options?: { highWaterMark?: number }) {
			let fd: number | null = null;
			const ensureOpen = () => {
				if (fd === null) fd = vfsStore.openSync(filePath, "w");
				return fd;
			};
			return {
				start() {},
				write(chunk: string | Uint8Array | ArrayBuffer): number {
					const handle = ensureOpen();
					const bytes =
						typeof chunk === "string"
							? textEncoder.encode(chunk)
							: chunk instanceof ArrayBuffer
								? new Uint8Array(chunk)
								: chunk;
					return vfsStore.writeSync(handle, bytes);
				},
				flush(): number {
					if (fd !== null) vfsStore.fsyncSync(fd);
					return 0;
				},
				async end(): Promise<number> {
					if (fd !== null) {
						vfsStore.fsyncSync(fd);
						vfsStore.closeSync(fd);
						fd = null;
					} else {
						// Ensure empty file exists if end() called without write()
						vfsStore.writeFileSync(filePath, new Uint8Array(0));
					}
					return 0;
				},
				ref() {},
				unref() {},
			};
		},
	};
}

export async function write(filePath: string, data: string | Uint8Array | ArrayBuffer): Promise<number> {
	const bytes = typeof data === "string" ? textEncoder.encode(data) : data instanceof ArrayBuffer ? new Uint8Array(data) : data;
	vfsStore.writeFileSync(filePath, bytes);
	return bytes.byteLength;
}

export function which() { return null; }
export function deepEquals(a: unknown, b: unknown): boolean { return JSON.stringify(a) === JSON.stringify(b); }
export const hash = fallbackHash;
export function escapeHTML(s: unknown): string {
	return String(s ?? "")
		.replace(/&/g, "&amp;")
		.replace(/</g, "&lt;")
		.replace(/>/g, "&gt;")
		.replace(/"/g, "&quot;")
		.replace(/'/g, "&#x27;");
}
export function randomUUIDv7(): string { return globalThis.crypto?.randomUUID?.() ?? String(Date.now()); }
export function sleep(ms: number): Promise<void> { return new Promise(r => setTimeout(r, ms)); }
export const semver = { satisfies: () => true, order: () => 0 };
export const env: Record<string, string | undefined> = {};
export interface GlobScanOptions {
	cwd?: string;
	dot?: boolean;
	absolute?: boolean;
	onlyFiles?: boolean;
	followSymlinks?: boolean;
}

const REGEX_META_RE = /[\\^$.*+?()[\]{}|]/;
const MAX_BRACE_EXPANSIONS = 256;
const MAX_GLOB_DEPTH = 32;

function escapeRegexChar(ch: string): string {
	return REGEX_META_RE.test(ch) ? `\\${ch}` : ch;
}

function expandGlobBraces(pattern: string): string[] {
	const results: string[] = [];
	const queue: string[] = [pattern];
	while (queue.length > 0 && results.length < MAX_BRACE_EXPANSIONS) {
		const cur = queue.shift()!;
		let open = -1;
		let depth = 0;
		let segmentStart = -1;
		let close = -1;
		const parts: string[] = [];
		for (let i = 0; i < cur.length; i++) {
			const ch = cur[i]!;
			if (ch === "\\") {
				i++;
				continue;
			}
			if (ch === "{") {
				if (depth === 0) {
					open = i;
					segmentStart = i + 1;
				}
				depth++;
			} else if (ch === "}") {
				depth--;
				if (depth === 0 && open !== -1) {
					parts.push(cur.slice(segmentStart, i));
					close = i;
					break;
				}
			} else if (ch === "," && depth === 1) {
				parts.push(cur.slice(segmentStart, i));
				segmentStart = i + 1;
			}
		}
		if (close < 0 || parts.length <= 1) {
			results.push(cur);
			continue;
		}
		const prefix = cur.slice(0, open);
		const suffix = cur.slice(close + 1);
		for (const part of parts) {
			if (results.length + queue.length >= MAX_BRACE_EXPANSIONS) break;
			queue.push(prefix + part + suffix);
		}
	}
	return results.length > 0 ? results : [pattern];
}

type SegmentToken = { kind: "star" } | { kind: "unit"; src: string };

interface CompiledSegment {
	match: (segment: string) => boolean;
}

function compileGlobSegment(segment: string): CompiledSegment {
	const tokens: SegmentToken[] = [];
	let unitBuf = "";
	const flushUnit = () => {
		if (unitBuf.length > 0) {
			tokens.push({ kind: "unit", src: unitBuf });
			unitBuf = "";
		}
	};

	let i = 0;
	while (i < segment.length) {
		const ch = segment[i]!;
		if (ch === "\\") {
			const next = segment[i + 1];
			if (next !== undefined) {
				unitBuf += escapeRegexChar(next);
				i += 2;
			} else {
				unitBuf += "\\\\";
				i++;
			}
			continue;
		}
		if (ch === "*") {
			flushUnit();
			while (i + 1 < segment.length && segment[i + 1] === "*") i++;
			if (tokens.length === 0 || tokens[tokens.length - 1]!.kind !== "star") {
				tokens.push({ kind: "star" });
			}
			i++;
			continue;
		}
		if (ch === "?") {
			unitBuf += "[^/]";
			i++;
			continue;
		}
		if (ch === "[") {
			let j = i + 1;
			let cls = "";
			if (segment[j] === "!" || segment[j] === "^") {
				cls += "^/";
				j++;
			}
			if (segment[j] === "]") {
				cls += "\\]";
				j++;
			}
			while (j < segment.length && segment[j] !== "]") {
				const c = segment[j]!;
				if (c === "\\") {
					const next = segment[j + 1];
					if (next !== undefined) {
						cls += `\\${next}`;
						j += 2;
						continue;
					}
					cls += "\\\\";
					j++;
					continue;
				}
				cls += c === "/" ? "" : c;
				j++;
			}
			if (j >= segment.length) {
				unitBuf += "\\[";
				i++;
				continue;
			}
			const bracketExpr = `[${cls}]`;
			try {
				new RegExp(bracketExpr);
				unitBuf += bracketExpr;
			} catch {
				// Invalid character class (e.g. reversed range [z-a]): treat literally.
				for (let k = i; k <= j; k++) {
					unitBuf += escapeRegexChar(segment[k]!);
				}
			}
			i = j + 1;
			continue;
		}
		unitBuf += escapeRegexChar(ch);
		i++;
	}
	flushUnit();

	if (tokens.length === 0) {
		const exactEmpty = /^$/;
		return { match: s => exactEmpty.test(s) };
	}
	if (tokens.length === 1 && tokens[0]!.kind === "star") {
		const anyNonSlash = /^[^/]*$/;
		return { match: s => anyNonSlash.test(s) };
	}
	if (tokens.length === 1 && tokens[0]!.kind === "unit") {
		const re = new RegExp(`^${tokens[0]!.src}$`);
		return { match: s => re.test(s) };
	}
	const starCount = tokens.filter(t => t.kind === "star").length;
	if (starCount === 1) {
		const left = tokens[0]!.kind === "unit" ? tokens[0]!.src : "";
		const last = tokens[tokens.length - 1]!;
		const right = last.kind === "unit" ? last.src : "";
		const re = new RegExp(`^${left}[^/]*${right}$`);
		return { match: s => re.test(s) };
	}

	// Deterministic multi-star segment matcher (O(N * K), zero catastrophic backtracking).
	const leadingUnit = tokens[0]!.kind === "unit" ? new RegExp(`^${tokens[0]!.src}`) : null;
	const trailingUnit =
		tokens[tokens.length - 1]!.kind === "unit"
			? new RegExp(`${tokens[tokens.length - 1]!.src}$`)
			: null;
	const startIdx = leadingUnit ? 1 : 0;
	const endIdx = trailingUnit ? tokens.length - 1 : tokens.length;
	const middleUnits: RegExp[] = [];
	for (let k = startIdx; k < endIdx; k++) {
		const tok = tokens[k]!;
		if (tok.kind === "unit") {
			middleUnits.push(new RegExp(tok.src));
		}
	}

	return {
		match(s: string): boolean {
			let lo = 0;
			let hi = s.length;
			if (leadingUnit) {
				const m = leadingUnit.exec(s);
				if (!m) return false;
				lo = m[0].length;
			}
			if (trailingUnit) {
				const m = trailingUnit.exec(s.slice(lo));
				if (!m) return false;
				hi = s.length - m[0].length;
			}
			let cursor = lo;
			for (const unitRe of middleUnits) {
				const m = unitRe.exec(s.slice(cursor, hi));
				if (!m) return false;
				cursor += m.index + m[0].length;
			}
			return true;
		},
	};
}

interface CompiledGlobVariant {
	segments: Array<{ kind: "globstar" } | { kind: "seg"; matcher: CompiledSegment }>;
	hasGlobstar: boolean;
	maxDepth: number;
}

function compileGlobVariant(expanded: string): CompiledGlobVariant {
	const rawParts = expanded.split("/");
	const normalizedParts: string[] = [];
	for (let i = 0; i < rawParts.length; i++) {
		const part = rawParts[i]!;
		if (part === "**") {
			if (normalizedParts.length === 0 || normalizedParts[normalizedParts.length - 1] !== "**") {
				normalizedParts.push("**");
			}
		} else {
			normalizedParts.push(part);
		}
	}
	// Trailing "/**" (with a prefix) requires >= 1 child segment, equivalent to ".../**/*".
	if (normalizedParts.length > 1 && normalizedParts[normalizedParts.length - 1] === "**") {
		normalizedParts.push("*");
	}
	let hasGlobstar = false;
	const segments = normalizedParts.map(part => {
		if (part === "**") {
			hasGlobstar = true;
			return { kind: "globstar" as const };
		}
		return { kind: "seg" as const, matcher: compileGlobSegment(part) };
	});
	return {
		segments,
		hasGlobstar,
		maxDepth: hasGlobstar ? MAX_GLOB_DEPTH : Math.min(MAX_GLOB_DEPTH, segments.length),
	};
}

function matchGlobVariant(variant: CompiledGlobVariant, inputParts: string[]): boolean {
	const p = variant.segments;
	let pi = 0;
	let si = 0;
	let starPi = -1;
	let starSi = 0;
	while (si < inputParts.length) {
		if (pi < p.length && p[pi]!.kind === "seg" && p[pi]!.matcher.match(inputParts[si]!)) {
			pi++;
			si++;
		} else if (pi < p.length && p[pi]!.kind === "globstar") {
			starPi = pi;
			starSi = si;
			pi++;
		} else if (starPi !== -1) {
			pi = starPi + 1;
			starSi++;
			si = starSi;
		} else {
			return false;
		}
	}
	while (pi < p.length && p[pi]!.kind === "globstar") {
		pi++;
	}
	return pi === p.length;
}

export class Glob {
	readonly pattern: string;
	readonly options: GlobScanOptions;
	#variants: CompiledGlobVariant[];
	#maxDepth: number;

	constructor(pattern: string, options: GlobScanOptions = {}) {
		this.pattern = String(pattern ?? "").replace(/^(?:\.\/)+/, "");
		this.options = options;
		const expanded = expandGlobBraces(this.pattern);
		this.#variants = expanded.map(compileGlobVariant);
		this.#maxDepth = this.#variants.reduce((acc, v) => Math.max(acc, v.maxDepth), 1);
	}

	match(input: string): boolean {
		const normalized = String(input ?? "").replace(/\\/g, "/").replace(/^(?:\.\/)+/, "");
		if (normalized.length === 0) {
			return this.pattern === "";
		}
		const inputParts = normalized.split("/");
		for (const variant of this.#variants) {
			if (matchGlobVariant(variant, inputParts)) return true;
		}
		return false;
	}

	*scanSync(options?: string | GlobScanOptions): IterableIterator<string> {
		const opts: GlobScanOptions = typeof options === "string" ? { cwd: options } : (options ?? {});
		const rawCwd = opts.cwd ?? this.options.cwd ?? ".";
		const baseDir = path.isAbsolute(rawCwd) ? path.normalize(rawCwd) : vfsStore.resolvePath(rawCwd);
		const dot = opts.dot ?? this.options.dot ?? this.pattern.startsWith(".");
		const absolute = opts.absolute ?? this.options.absolute ?? false;
		const onlyFiles = opts.onlyFiles ?? this.options.onlyFiles ?? true;
		const followSymlinks = opts.followSymlinks ?? this.options.followSymlinks ?? false;

		const visited = new Set<string>();
		try {
			visited.add(vfsStore.realpathSync(baseDir));
		} catch {
			visited.add(vfsStore.resolvePath(baseDir));
		}

		const maxDepth = this.#maxDepth;
		const self = this;

		function* walk(dir: string, relDir: string, depth: number): IterableIterator<string> {
			let entries: VfsDirent[];
			try {
				entries = vfsStore.readdirSync(dir, { withFileTypes: true }) as VfsDirent[];
			} catch (err: any) {
				if (err?.code === "ENOENT" || err?.code === "ENOTDIR") return;
				throw err;
			}
			entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
			for (const entry of entries) {
				if (!dot && entry.name.startsWith(".")) continue;
				const rel = relDir ? `${relDir}/${entry.name}` : entry.name;
				const fullPath = path.posix.join(baseDir, rel);
				let isDir = entry.isDirectory();
				let isFile = entry.isFile();
				if (entry.isSymbolicLink()) {
					if (followSymlinks) {
						let st;
						try {
							st = vfsStore.statSync(fullPath, { throwIfNoEntry: false });
						} catch {
							continue;
						}
						if (!st) continue;
						isDir = st.isDirectory();
						isFile = st.isFile();
					} else {
						isDir = false;
						isFile = false;
					}
				}
				if ((!onlyFiles || isFile) && self.match(rel)) {
					yield absolute ? fullPath : rel;
				}
				if (isDir && depth < maxDepth && depth < MAX_GLOB_DEPTH) {
					if (followSymlinks) {
						let real: string;
						try {
							real = vfsStore.realpathSync(fullPath);
						} catch {
							continue;
						}
						if (visited.has(real)) continue;
						visited.add(real);
					}
					yield* walk(fullPath, rel, depth + 1);
				}
			}
		}

		yield* walk(baseDir, "", 1);
	}

	async *scan(options?: string | GlobScanOptions): AsyncIterableIterator<string> {
		for (const item of this.scanSync(options)) {
			yield item;
		}
	}
}

export default {
	YAML,
	JSONC,
	JSONL,
	$,
	Cookie,
	CookieMap,
	file,
	write,
	spawn,
	spawnSync,
	exec,
	execSync,
	execFile,
	execFileSync,
	fork,
	which,
	deepEquals,
	escapeHTML,
	hash,
	CryptoHasher,
	SHA256,
	SHA1,
	randomUUIDv7,
	sleep,
	semver,
	env,
	Glob,
	serialize,
	deserialize,
	memoryUsage,
	heapStats,
	jscDescribe,
	startRemoteDebugger,
	profile,
	samplingProfilerStackTraces,
	startSamplingProfiler,
	estimateShallowMemoryUsageOf,
	dlopen,
	FFIType,
	ptr,
	Database,
	Statement,
	constants,
	ok,
	equal,
	strictEqual,
	deepStrictEqual,
	fail,
	createRequire,
	isBuiltin,
	builtinModules,
	Worker,
	MessageChannel,
	MessagePort,
	receiveMessageOnPort,
	isMainThread,
	parentPort,
	workerData,
	createContext,
	runInContext,
	runInNewContext,
	runInThisContext,
	Script,
	getHeapStatistics,
	Session,
	open,
	close,
	createInterface,
	emitKeypressEvents,
	Readable,
	Writable,
	PassThrough,
	Transform,
	pipeline,
	gzip,
	gunzip,
	gzipSync,
	gunzipSync,
	brotliDecompressSync,
	zstdCompressSync,
	zstdDecompressSync,
	zstdCompress,
	zstdDecompress,
	createGzip,
	createGunzip,
	createInflate,
	createBrotliDecompress,
	createZstdCompress,
	createZstdDecompress,
	connect,
	createConnection,
	createServer,
	request,
	get,
	Agent,
	DEFAULT_CIPHERS,
	rootCertificates,
	getCACertificates,
	trace,
	metrics,
	context,
	propagation,
	SpanStatusCode,
	SpanKind,
	OTLPTraceExporter,
	OTLPMetricExporter,
	OTLPLogExporter,
	NodeTracerProvider,
	MeterProvider,
	LoggerProvider,
	AsyncHooksContextManager,
	resourceFromAttributes,
};
