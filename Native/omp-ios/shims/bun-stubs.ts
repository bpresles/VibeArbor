// Safe browser/iOS stubs for Bun-only and desktop-only builtins (Guideline 2.5.2 compliant).
import * as YAMLImpl from "../../vendor/oh-my-pi/node_modules/yaml/browser/index.js";
import { fallbackCryptoHasher, fallbackHash, fallbackSHA1, fallbackSHA256 } from "../../vendor/oh-my-pi/packages/utils/src/bun/crypto";
import { vfsStore } from "../src/vfs-store";
import { Buffer } from "./node-buffer";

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
export function dlopen() { throw new Error("bun:ffi is disabled on iPadOS (App Store Guideline 2.5.2)"); }
export const FFIType = {};
export function ptr() { throw new Error("bun:ffi is disabled on iPadOS"); }

// ── bun:sqlite (throws explicit error for unstubbed callers) ──
export class Database {
	constructor() { throw new Error("bun:sqlite is disabled inside omp-ios WKWebView (use storage shims)"); }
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
export class Worker { constructor() { throw new Error("worker_threads disabled inside omp-ios WKWebView"); } }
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
	throw new Error(`node:child_process.${op} is disabled on iPadOS (App Store Guideline 2.5.2)`);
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
export function runInContext(): never { throw new Error("node:vm is disabled on iPadOS (App Store Guideline 2.5.2)"); }
export function runInNewContext(): never { throw new Error("node:vm is disabled on iPadOS (App Store Guideline 2.5.2)"); }
export function runInThisContext(): never { throw new Error("node:vm is disabled on iPadOS (App Store Guideline 2.5.2)"); }
export class Script { constructor() { throw new Error("node:vm is disabled on iPadOS (App Store Guideline 2.5.2)"); } }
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
export function connect() { throw new Error("node:tls/net disabled inside omp-ios WKWebView"); }
export function createConnection() { throw new Error("node:net.createConnection disabled inside omp-ios WKWebView"); }
export function createServer() { throw new Error("node:net/http server disabled inside omp-ios WKWebView"); }
export function request() { throw new Error("node:http(s) request disabled inside omp-ios WKWebView (use fetch)"); }
export function get() { throw new Error("node:http(s) get disabled inside omp-ios WKWebView (use fetch)"); }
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

export const CryptoHasher = fallbackCryptoHasher;
export const SHA256 = fallbackSHA256;
export const SHA1 = fallbackSHA1;

export function $() { throw new Error("Bun shell $ is disabled inside omp-ios WKWebView"); }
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
		text: async () => String(vfsStore.readFileSync(filePath, "utf8")),
		json: async () => JSON.parse(String(vfsStore.readFileSync(filePath, "utf8"))),
		bytes: async () => new Uint8Array(vfsStore.readFileSync(filePath) as Uint8Array),
		arrayBuffer: async () => {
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
export function randomUUIDv7(): string { return globalThis.crypto?.randomUUID?.() ?? String(Date.now()); }
export function sleep(ms: number): Promise<void> { return new Promise(r => setTimeout(r, ms)); }
export const semver = { satisfies: () => true, order: () => 0 };
export const env: Record<string, string | undefined> = {};
export const Glob = class {
	match() { return false; }
	*scanSync() {}
	async *scan() {}
};

export default {
	YAML,
	JSONC,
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
