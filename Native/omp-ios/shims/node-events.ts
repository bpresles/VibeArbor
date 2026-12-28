type Listener = (...args: any[]) => void;

export class EventEmitter {
	#listeners = new Map<string | symbol, Listener[]>();

	on(event: string | symbol, fn: Listener): this {
		const list = this.#listeners.get(event) ?? [];
		list.push(fn);
		this.#listeners.set(event, list);
		return this;
	}
	addListener(event: string | symbol, fn: Listener): this { return this.on(event, fn); }
	once(event: string | symbol, fn: Listener): this {
		const wrapper: Listener = (...args) => {
			this.off(event, wrapper);
			fn(...args);
		};
		return this.on(event, wrapper);
	}
	off(event: string | symbol, fn: Listener): this {
		const list = this.#listeners.get(event);
		if (!list) return this;
		this.#listeners.set(event, list.filter(item => item !== fn));
		return this;
	}
	removeListener(event: string | symbol, fn: Listener): this { return this.off(event, fn); }
	removeAllListeners(event?: string | symbol): this {
		if (event === undefined) this.#listeners.clear();
		else this.#listeners.delete(event);
		return this;
	}
	emit(event: string | symbol, ...args: any[]): boolean {
		const list = this.#listeners.get(event);
		if (!list || list.length === 0) return false;
		for (const fn of [...list]) fn(...args);
		return true;
	}
	listenerCount(event: string | symbol): number {
		return this.#listeners.get(event)?.length ?? 0;
	}
	setMaxListeners(): this { return this; }
}

export default { EventEmitter };
