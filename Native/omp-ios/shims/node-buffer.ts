const encoder = new TextEncoder();
const decoder = new TextDecoder();

function bytesToHex(bytes: Uint8Array): string {
	let out = "";
	for (let i = 0; i < bytes.length; i++) out += bytes[i]!.toString(16).padStart(2, "0");
	return out;
}

function bytesToBase64(bytes: Uint8Array): string {
	let bin = "";
	for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]!);
	return btoa(bin);
}

function base64ToBytes(b64: string): Uint8Array {
	const bin = atob(b64);
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

function hexToBytes(hex: string): Uint8Array {
	const clean = hex.length % 2 === 0 ? hex : `0${hex}`;
	const out = new Uint8Array(clean.length / 2);
	for (let i = 0; i < out.length; i++) out[i] = Number.parseInt(clean.slice(i * 2, i * 2 + 2), 16);
	return out;
}

export class BufferShim extends Uint8Array {
	static from(input: string | ArrayBuffer | ArrayBufferView | ArrayLike<number>, encoding: string = "utf8"): BufferShim {
		let bytes: Uint8Array;
		if (typeof input === "string") {
			const enc = encoding.toLowerCase();
			if (enc === "base64") bytes = base64ToBytes(input);
			else if (enc === "hex") bytes = hexToBytes(input);
			else bytes = encoder.encode(input);
		} else if (input instanceof ArrayBuffer) {
			bytes = new Uint8Array(input);
		} else if (ArrayBuffer.isView(input)) {
			bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
		} else {
			bytes = Uint8Array.from(input);
		}
		return Object.setPrototypeOf(bytes.slice(), BufferShim.prototype) as BufferShim;
	}

	static alloc(size: number, fill: number = 0): BufferShim {
		const buf = new BufferShim(size);
		if (fill !== 0) buf.fill(fill);
		return buf;
	}

	static allocUnsafe(size: number): BufferShim {
		return new BufferShim(size);
	}

	static concat(list: readonly Uint8Array[], totalLength?: number): BufferShim {
		const total = totalLength ?? list.reduce((sum, item) => sum + item.byteLength, 0);
		const out = new BufferShim(total);
		let offset = 0;
		for (const item of list) {
			const copy = offset + item.byteLength <= total ? item : item.subarray(0, total - offset);
			out.set(copy, offset);
			offset += copy.byteLength;
			if (offset >= total) break;
		}
		return out;
	}

	static byteLength(input: string | ArrayBufferView | ArrayBuffer, encoding: string = "utf8"): number {
		if (typeof input === "string") return BufferShim.from(input, encoding).byteLength;
		return input.byteLength;
	}

	static isBuffer(value: unknown): value is BufferShim {
		return value instanceof BufferShim || value instanceof Uint8Array;
	}

	copy(target: Uint8Array, targetStart = 0, sourceStart = 0, sourceEnd = this.length): number {
		const tStart = Math.max(0, Math.min(Math.trunc(targetStart), target.length));
		const sStart = Math.max(0, Math.min(Math.trunc(sourceStart), this.length));
		const sEnd = Math.max(sStart, Math.min(Math.trunc(sourceEnd), this.length));
		const len = Math.min(sEnd - sStart, target.length - tStart);
		if (len <= 0) return 0;
		target.set(this.subarray(sStart, sStart + len), tStart);
		return len;
	}

	override toString(encoding: string = "utf8"): string {
		const enc = encoding.toLowerCase();
		if (enc === "base64") return bytesToBase64(this);
		if (enc === "hex") return bytesToHex(this);
		return decoder.decode(this);
	}
}

export const Buffer = (typeof globalThis.Buffer === "function" ? globalThis.Buffer : BufferShim) as typeof BufferShim;
export default { Buffer };
