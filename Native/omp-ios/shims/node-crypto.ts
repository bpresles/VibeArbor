import { fallbackCryptoHasher } from "../../vendor/oh-my-pi/packages/utils/src/bun/crypto";
import { Buffer } from "./node-buffer";

export function randomUUID(): string {
	if (typeof globalThis.crypto?.randomUUID === "function") return globalThis.crypto.randomUUID();
	const b = randomBytes(16);
	b[6] = (b[6]! & 0x0f) | 0x40;
	b[8] = (b[8]! & 0x3f) | 0x80;
	const h = [...b].map(x => x.toString(16).padStart(2, "0")).join("");
	return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

export function randomBytes(size: number): Buffer {
	const out = Buffer.alloc(size);
	globalThis.crypto.getRandomValues(out);
	return out;
}

export function randomInt(min: number, max?: number): number {
	const lo = max === undefined ? 0 : min;
	const hi = max === undefined ? min : max;
	const range = hi - lo;
	if (range <= 0) throw new RangeError("max must be greater than min");
	const arr = new Uint32Array(1);
	globalThis.crypto.getRandomValues(arr);
	return lo + (arr[0]! % range);
}

class NodeHashAdapter {
	#inner: InstanceType<typeof fallbackCryptoHasher>;

	constructor(algorithm: string, hmacKey?: string | Uint8Array | ArrayBuffer) {
		const norm = algorithm.toLowerCase().replace(/[^a-z0-9]/g, "");
		this.#inner = new fallbackCryptoHasher(norm as any, hmacKey as any);
	}

	update(data: string | Uint8Array | ArrayBuffer, encoding?: string): this {
		this.#inner.update(data as any, encoding as any);
		return this;
	}

	digest(): Buffer;
	digest(encoding: "hex" | "base64" | "base64url" | "utf8"): string;
	digest(encoding?: "hex" | "base64" | "base64url" | "utf8"): Buffer | string {
		if (!encoding) {
			return Buffer.from(this.#inner.digest() as Uint8Array);
		}
		return this.#inner.digest(encoding as any);
	}
}

export function createHash(algorithm: string): NodeHashAdapter {
	return new NodeHashAdapter(algorithm);
}

export function createHmac(algorithm: string, key: string | Uint8Array | ArrayBuffer): NodeHashAdapter {
	return new NodeHashAdapter(algorithm, key);
}

export function timingSafeEqual(a: Uint8Array, b: Uint8Array): boolean {
	if (a.length !== b.length) return false;
	let diff = 0;
	for (let i = 0; i < a.length; i++) diff |= a[i]! ^ b[i]!;
	return diff === 0;
}

export function createCipheriv() { throw new Error("node:crypto createCipheriv disabled"); }
export function createDecipheriv() { throw new Error("node:crypto createDecipheriv disabled"); }
export function hkdfSync() { throw new Error("node:crypto hkdfSync disabled"); }
export function scryptSync() { throw new Error("node:crypto scryptSync disabled"); }
export function pbkdf2Sync() { throw new Error("node:crypto pbkdf2Sync disabled"); }
export function getHashes(): string[] { return ["sha1", "sha256", "sha512", "md5"]; }
export function verify(): boolean { return false; }

export default {
	randomUUID,
	randomBytes,
	randomInt,
	createHash,
	createHmac,
	timingSafeEqual,
	createCipheriv,
	createDecipheriv,
	hkdfSync,
	scryptSync,
	pbkdf2Sync,
	getHashes,
	verify,
};
