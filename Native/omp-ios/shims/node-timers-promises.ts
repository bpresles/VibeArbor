export const scheduler = {
	wait(ms: number = 0, options?: { signal?: AbortSignal }): Promise<void> {
		return new Promise((resolve, reject) => {
			if (options?.signal?.aborted) {
				reject(options.signal.reason ?? new Error("Aborted"));
				return;
			}
			const id = setTimeout(() => {
				options?.signal?.removeEventListener("abort", onAbort);
				resolve();
			}, ms);
			const onAbort = () => {
				clearTimeout(id);
				reject(options?.signal?.reason ?? new Error("Aborted"));
			};
			options?.signal?.addEventListener("abort", onAbort, { once: true });
		});
	},
};

export const setTimeout = (ms: number = 0, value?: unknown): Promise<unknown> =>
	scheduler.wait(ms).then(() => value);

export const setImmediate = (value?: unknown): Promise<unknown> =>
	new Promise(resolve => queueMicrotask(() => resolve(value)));

export default { scheduler, setTimeout, setImmediate };
