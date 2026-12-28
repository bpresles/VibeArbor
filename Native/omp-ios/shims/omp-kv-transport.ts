export type OmpStoreName = "agent" | "history" | "sessionIndex";

export type OmpStoreRpcMessage =
	| { type: "ompStore.set"; store: OmpStoreName; namespace?: OmpStoreName; key: string; value: unknown }
	| { type: "ompStore.delete"; store: OmpStoreName; namespace?: OmpStoreName; key: string };

export type OmpStoreTransport = (message: OmpStoreRpcMessage) => void | Promise<void>;

let customTransport: OmpStoreTransport | null = null;
const pendingOps: OmpStoreRpcMessage[] = [];
let flushScheduled = false;
const inFlight = new Set<Promise<void>>();

export function setOmpStoreTransport(transport: OmpStoreTransport | null): void {
	customTransport = transport;
}

export function getOmpStoreTransport(): OmpStoreTransport | null {
	return customTransport;
}

function normalizeRpcMessage(msg: OmpStoreRpcMessage): OmpStoreRpcMessage {
	const ns = msg.namespace ?? msg.store;
	return { ...msg, store: ns, namespace: ns };
}

function dispatchRpc(msg: OmpStoreRpcMessage): Promise<void> {
	const normalized = normalizeRpcMessage(msg);
	const transport =
		customTransport ??
		((payload: OmpStoreRpcMessage) => {
			const handler = (globalThis as any).webkit?.messageHandlers?.vaOmp;
			if (handler && typeof handler.postMessage === "function") {
				handler.postMessage(payload);
			}
		});
	try {
		const res = transport(normalized);
		if (res && typeof (res as Promise<void>).then === "function") {
			return res as Promise<void>;
		}
	} catch {
		// Store persistence RPC failures must never crash agent runtime.
	}
	return Promise.resolve();
}

export function enqueueOmpStoreOp(msg: OmpStoreRpcMessage): void {
	const normalized = normalizeRpcMessage(msg);
	// Coalesce consecutive writes/deletes to the same (store, key).
	for (let i = pendingOps.length - 1; i >= 0; i--) {
		const prev = pendingOps[i]!;
		if (prev.store === normalized.store && prev.key === normalized.key) {
			pendingOps.splice(i, 1);
			break;
		}
	}
	pendingOps.push(normalized);
	if (!flushScheduled) {
		flushScheduled = true;
		queueMicrotask(() => {
			void flushOmpStores();
		});
	}
}

export async function flushOmpStores(): Promise<void> {
	flushScheduled = false;
	while (pendingOps.length > 0) {
		const batch = pendingOps.splice(0, pendingOps.length);
		const p = (async () => {
			for (const op of batch) {
				await dispatchRpc(op);
			}
		})();
		inFlight.add(p);
		try {
			await p;
		} finally {
			inFlight.delete(p);
		}
	}
	if (inFlight.size > 0) {
		await Promise.all([...inFlight]);
	}
}

export function clearPendingOmpStoreOps(): void {
	pendingOps.length = 0;
	flushScheduled = false;
}
