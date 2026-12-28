export function randomUUID(): string {
	if (typeof globalThis.crypto?.randomUUID === "function") return globalThis.crypto.randomUUID();
	const b = randomBytes(16);
	b[6] = (b[6]! & 0x0f) | 0x40;
	b[8] = (b[8]! & 0x3f) | 0x80;
	const h = [...b].map(x => x.toString(16).padStart(2, "0")).join("");
	return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

export function randomBytes(size: number): Uint8Array {
	const out = new Uint8Array(size);
	globalThis.crypto.getRandomValues(out);
	return out;
}

export function createHash() {
	throw new Error("node:crypto createHash is not bundled in omp-ios");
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
export function createHmac() { throw new Error("node:crypto createHmac disabled"); }

export default { randomUUID, randomBytes, createHash, timingSafeEqual, createCipheriv, createDecipheriv, hkdfSync, createHmac };
