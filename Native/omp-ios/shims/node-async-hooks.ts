export class AsyncLocalStorage<T> {
	#store: T | undefined;
	getStore(): T | undefined { return this.#store; }
	run<R>(store: T, callback: (...args: any[]) => R, ...args: any[]): R {
		const prev = this.#store;
		this.#store = store;
		let isAsync = false;
		try {
			const res = callback(...args);
			if (
				res !== null &&
				(typeof res === "object" || typeof res === "function") &&
				typeof (res as PromiseLike<unknown>).then === "function"
			) {
				isAsync = true;
				return Promise.resolve(res).finally(() => {
					if (this.#store === store) {
						this.#store = prev;
					}
				}) as unknown as R;
			}
			return res;
		} finally {
			if (!isAsync) {
				this.#store = prev;
			}
		}
	}
	enterWith(store: T): void { this.#store = store; }
	disable(): void { this.#store = undefined; }
}
export default { AsyncLocalStorage };
