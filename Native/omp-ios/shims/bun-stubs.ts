// Safe browser/iOS stubs for Bun-only and desktop-only builtins (Guideline 2.5.2 compliant).
export function profile() { return null; }
export function samplingProfilerStackTraces() { return []; }
export function startSamplingProfiler() {}
export function estimateShallowMemoryUsageOf() { return 0; }
export function dlopen() { throw new Error("bun:ffi is disabled on iPadOS (App Store Guideline 2.5.2)"); }
export const FFIType = {};
export function ptr() { throw new Error("bun:ffi is disabled on iPadOS"); }
export class Database {
	constructor() { throw new Error("bun:sqlite is disabled inside omp-ios WKWebView"); }
}
export const constants = {};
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
export function createRequire() { return () => { throw new Error("node:module createRequire is disabled on iPadOS"); }; }
export class Worker { constructor() { throw new Error("worker_threads disabled inside omp-ios WKWebView"); } }
export const isMainThread = true;
export const parentPort = null;
export const workerData = null;
export class Readable {}
export class Writable {}
export class PassThrough {}
export class Transform {}
export function gzip(_buf: unknown, cb?: Function) { if (cb) cb(new Error("zlib disabled")); }
export function gunzip(_buf: unknown, cb?: Function) { if (cb) cb(new Error("zlib disabled")); }
export function gzipSync(buf: Uint8Array): Uint8Array { return buf; }
export function gunzipSync(buf: Uint8Array): Uint8Array { return buf; }
export function brotliDecompressSync(buf: Uint8Array): Uint8Array { return buf; }
export function zstdDecompressSync(buf: Uint8Array): Uint8Array { return buf; }
export function connect() { throw new Error("node:tls/net disabled inside omp-ios WKWebView"); }
export const rootCertificates: string[] = [];
export function getCACertificates(): string[] { return []; }
export const trace = { getTracer: () => ({ startActiveSpan: (_n: string, fn: any) => fn({ end() {}, setAttribute() {}, setStatus() {}, recordException() {} }) }) };
export const context = { active: () => ({}) };
export const SpanStatusCode = { OK: 1, ERROR: 2, UNSET: 0 };
export const YAML = { parse: (s: string) => JSON.parse(s), stringify: (v: unknown) => JSON.stringify(v) };
export function $() { throw new Error("Bun shell $ is disabled inside omp-ios WKWebView"); }
export class Cookie {}
export class CookieMap {}
export function file() { throw new Error("Bun.file is disabled inside omp-ios WKWebView"); }
export function write() { throw new Error("Bun.write is disabled inside omp-ios WKWebView"); }
export function spawn() { throw new Error("Bun.spawn is disabled on iPadOS (Guideline 2.5.2)"); }
export function which() { return null; }
export function deepEquals(a: unknown, b: unknown): boolean { return JSON.stringify(a) === JSON.stringify(b); }
export function hash() { return 0; }
export function randomUUIDv7(): string { return globalThis.crypto?.randomUUID?.() ?? String(Date.now()); }
export default {
	YAML,
	$,
	Cookie,
	CookieMap,
	file,
	write,
	spawn,
	which,
	deepEquals,
	hash,
	randomUUIDv7,
	profile,
	samplingProfilerStackTraces,
	startSamplingProfiler,
	estimateShallowMemoryUsageOf,
	dlopen,
	FFIType,
	ptr,
	Database,
	constants,
	ok,
	equal,
	strictEqual,
	deepStrictEqual,
	fail,
	createRequire,
	Worker,
	isMainThread,
	parentPort,
	workerData,
	Readable,
	Writable,
	PassThrough,
	Transform,
	gzip,
	gunzip,
	gzipSync,
	gunzipSync,
	brotliDecompressSync,
	zstdDecompressSync,
	connect,
	rootCertificates,
	trace,
	context,
	SpanStatusCode,
};
