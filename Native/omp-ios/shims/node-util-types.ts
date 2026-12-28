export function isPromise(value: unknown): value is Promise<unknown> {
	return (
		value instanceof Promise ||
		(typeof value === "object" &&
			value !== null &&
			typeof (value as { then?: unknown }).then === "function" &&
			typeof (value as { catch?: unknown }).catch === "function")
	);
}
export function isAnyArrayBuffer(value: unknown): boolean {
	return value instanceof ArrayBuffer || (typeof SharedArrayBuffer !== "undefined" && value instanceof SharedArrayBuffer);
}
export function isUint8Array(value: unknown): value is Uint8Array {
	return value instanceof Uint8Array;
}
export default { isPromise, isAnyArrayBuffer, isUint8Array };
