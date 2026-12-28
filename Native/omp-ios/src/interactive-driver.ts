import type { TerminalDriverOptions } from "@oh-my-pi/pi-tui/driver/index";

type Listener = (...args: never[]) => void;

class DriverEmitter {
	readonly #listeners = new Map<string, Set<Listener>>();

	on(event: string, listener: Listener): this {
		let set = this.#listeners.get(event);
		if (!set) {
			set = new Set();
			this.#listeners.set(event, set);
		}
		set.add(listener);
		return this;
	}

	off(event: string, listener: Listener): this {
		this.#listeners.get(event)?.delete(listener);
		return this;
	}

	emit(event: string, ...args: unknown[]): void {
		for (const listener of [...(this.#listeners.get(event) ?? [])]) {
			(listener as (...values: unknown[]) => void)(...args);
		}
	}

	clear(): void {
		this.#listeners.clear();
	}
}

class DriverStdin extends DriverEmitter {
	readonly isTTY = true;
	isRaw = false;

	setRawMode(mode: boolean): this {
		this.isRaw = mode;
		return this;
	}

	resume(): this {
		return this;
	}

	pause(): this {
		return this;
	}
}

class DriverStdout extends DriverEmitter {
	readonly isTTY = true;

	constructor(
		public columns: number,
		public rows: number,
	) {
		super();
	}
}

const DA1_QUERY = "\x1b[c";
const CURSOR_QUERY = "\x1b[6n";
const OSC_11_QUERY_BEL = "\x1b]11;?\x07";
const OSC_11_QUERY_ST = "\x1b]11;?\x1b\\";
const MODE_2031_QUERY = "\x1b[?2031$p";
const SCHEME_QUERY = "\x1b[?996n";

export interface InteractiveDriverInit {
	readonly columns?: number;
	readonly rows?: number;
	readonly dark?: boolean;
	readonly env?: Record<string, string | undefined>;
	readonly driver?: Omit<TerminalDriverOptions, "sink" | "stdin" | "stdout" | "events" | "env">;
	readonly onOutput: (ansi: string) => void;
	readonly onTitle?: (title: string) => void;
	readonly onInputFlushed?: () => void;
	readonly cursor?: () => { readonly x: number; readonly y: number };
}

export interface InteractiveDriver {
	readonly options: TerminalDriverOptions;
	feedRawInput(data: string): void;
	resize(cols: number, rows: number): void;
	setDark(dark: boolean): void;
	dispose(): void;
}

/**
 * Upstream `@oh-my-pi/pi-tui` `TerminalDriverOptions` adapter for SwiftTerm over
 * the WKWebView bridge, modeled directly on `packages/tui/src/testing/memory-terminal.ts`.
 */
export function createInteractiveDriver(init: InteractiveDriverInit): InteractiveDriver {
	const cols = Math.max(20, Math.floor(init.columns ?? 80));
	const rows = Math.max(6, Math.floor(init.rows ?? 24));
	let dark = init.dark ?? true;
	let disposed = false;

	const stdin = new DriverStdin();
	const stdout = new DriverStdout(cols, rows);
	const events = new DriverEmitter();
	const env: Record<string, string | undefined> = {
		TERM: "xterm-256color",
		COLORTERM: "truecolor",
		COLORFGBG: dark ? "15;0" : "0;15",
		...init.env,
	};

	let pendingChunks: string[] = [];
	let flushScheduled = false;
	let appearanceReporter: ((appearance: "dark" | "light") => void) | null = null;

	const flushOutput = (): void => {
		flushScheduled = false;
		if (disposed || pendingChunks.length === 0) {
			pendingChunks = [];
			return;
		}
		const merged = pendingChunks.join("");
		pendingChunks = [];
		init.onOutput(merged);
	};

	const feedRawInput = (data: string): void => {
		if (disposed || !data) return;
		stdin.emit("data", Buffer.from(data, "utf8"));
	};

	const options: TerminalDriverOptions = {
		platform: "darwin",
		conpty: false,
		tmux: () => null,
		macAppearance: report => {
			appearanceReporter = report;
			report(dark ? "dark" : "light");
			return {
				stop: () => {
					if (appearanceReporter === report) appearanceReporter = null;
				},
			};
		},
		...init.driver,
		clock: {
			now: () => performance.now(),
			schedule(ms, fn) {
				if (ms <= 0) {
					let cancelled = false;
					queueMicrotask(() => {
						if (cancelled || disposed) return;
						fn();
						init.onInputFlushed?.();
					});
					return () => {
						cancelled = true;
					};
				}
				let cancelled = false;
				const timer = setTimeout(() => {
					if (cancelled || disposed) return;
					fn();
					init.onInputFlushed?.();
				}, ms);
				return () => {
					cancelled = true;
					clearTimeout(timer);
				};
			},
		},
		decoder: {
			keyTimeout: 0,
			reportTimeout: 5,
			...(init.driver?.decoder ?? {}),
		},
		env,
		sink: {
			write: data => {
				if (disposed || !data) return;
				pendingChunks.push(data);
				if (!flushScheduled) {
					flushScheduled = true;
					queueMicrotask(flushOutput);
				}

				if (init.onTitle) {
					const titleMatch = /\x1b\](?:0|2);([^\x07\x1b]*)(?:\x07|\x1b\\)/.exec(data);
					if (titleMatch?.[1] !== undefined) {
						init.onTitle(titleMatch[1]);
					}
				}

				let replies = "";
				for (let at = data.indexOf(DA1_QUERY); at !== -1; at = data.indexOf(DA1_QUERY, at + 1)) {
					replies += "\x1b[?62c";
				}
				if (data.includes(CURSOR_QUERY)) {
					const cursor = init.cursor?.();
					replies += `\x1b[${(cursor?.y ?? 0) + 1};${(cursor?.x ?? 0) + 1}R`;
				}
				if (data.includes(OSC_11_QUERY_BEL) || data.includes(OSC_11_QUERY_ST)) {
					replies += dark ? "\x1b]11;rgb:0000/0000/0000\x07" : "\x1b]11;rgb:ffff/ffff/ffff\x07";
				}
				if (data.includes(MODE_2031_QUERY)) {
					replies += "\x1b[?2031;1$y";
				}
				if (data.includes(SCHEME_QUERY)) {
					replies += dark ? "\x1b[?997;1n" : "\x1b[?997;2n";
				}
				if (replies) {
					queueMicrotask(() => feedRawInput(replies));
				}
			},
			flush: async () => {
				flushOutput();
			},
		},
		stdin,
		stdout,
		events,
	};

	return {
		options,
		feedRawInput,
		resize(nextCols: number, nextRows: number) {
			if (disposed) return;
			const clampedCols = Math.max(20, Math.floor(nextCols));
			const clampedRows = Math.max(6, Math.floor(nextRows));
			if (stdout.columns === clampedCols && stdout.rows === clampedRows) return;
			stdout.columns = clampedCols;
			stdout.rows = clampedRows;
			stdout.emit("resize");
		},
		setDark(nextDark: boolean) {
			if (disposed || dark === nextDark) return;
			dark = nextDark;
			env.COLORFGBG = dark ? "15;0" : "0;15";
			const reply = dark ? "\x1b[?997;1n" : "\x1b[?997;2n";
			queueMicrotask(() => {
				if (disposed) return;
				appearanceReporter?.(dark ? "dark" : "light");
				feedRawInput(reply);
			});
		},
		dispose() {
			if (disposed) return;
			flushOutput();
			disposed = true;
			pendingChunks = [];
			appearanceReporter = null;
			stdin.clear();
			stdout.clear();
			events.clear();
		},
	};
}
