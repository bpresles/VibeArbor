import type { FramePlan, InputEvent, ReplayListener, TerminalCapabilities, TerminalDriver } from "@oh-my-pi/pi-tui/driver/contract";
import { InputDecoder } from "@oh-my-pi/pi-tui/driver/input/decoder";
import { FrameWriter, type OutputSink } from "@oh-my-pi/pi-tui/driver/output/writer";

export interface SwiftTermDriverOptions {
	columns: number;
	rows: number;
	dark: boolean;
	onOutput: (ansi: string) => void;
	onTitle?: (title: string) => void;
}

/**
 * Upstream `@oh-my-pi/pi-tui` `TerminalDriver` backed by SwiftTerm over the
 * `vaOmp` WKWebView message channel (zero Unix PTY required).
 */
export class SwiftTermDriver implements TerminalDriver {
	#columns: number;
	#rows: number;
	#dark: boolean;
	#onOutput: (ansi: string) => void;
	#onTitle: (title: string) => void;
	#writer: FrameWriter;
	#decoder: InputDecoder;
	#inputListeners = new Set<(event: InputEvent) => void>();
	#resizeListeners = new Set<(columns: number, rows: number) => void>();
	#capsListeners = new Set<(caps: TerminalCapabilities) => void>();
	#replayListeners = new Set<ReplayListener>();
	#started = false;
	#pendingChunks: string[] = [];
	#flushScheduled = false;

	constructor(options: SwiftTermDriverOptions) {
		this.#columns = Math.max(20, Math.floor(options.columns || 80));
		this.#rows = Math.max(6, Math.floor(options.rows || 24));
		this.#dark = options.dark;
		this.#onOutput = options.onOutput;
		this.#onTitle = options.onTitle ?? (() => {});

		const sink: OutputSink = {
			write: (data: string) => {
				if (!data) return;
				this.#pendingChunks.push(data);
				if (!this.#flushScheduled) {
					this.#flushScheduled = true;
					queueMicrotask(() => this.#flushOutput());
				}
			},
			flush: async () => {
				this.#flushOutput();
			},
		};

		this.#writer = new FrameWriter({
			sink,
			columns: this.#columns,
			rows: this.#rows,
			synchronizedOutput: () => true,
			multiplexer: () => false,
			inPlaceResize: () => true,
			resizeScrollback: "rebuild",
			canReplay: () => true,
			onInvalidate: (request, cause) => {
				if (request === "replay") {
					for (const listener of [...this.#replayListeners]) listener(cause);
				} else {
					for (const listener of [...this.#resizeListeners]) listener(this.#columns, this.#rows);
				}
			},
		});

		this.#decoder = new InputDecoder({
			input: event => {
				for (const listener of [...this.#inputListeners]) listener(event);
			},
			reply: () => {
				// SwiftTerm reports capabilities natively; terminal replies are ignored.
			},
		});
	}

	get columns(): number {
		return this.#columns;
	}

	get rows(): number {
		return this.#rows;
	}

	get capabilities(): TerminalCapabilities {
		return {
			truecolor: true,
			colors: 16_777_216,
			synchronizedOutput: true,
			hyperlinks: true,
			textSizing: false,
			images: null,
			kittyKeyboard: false,
			bracketedPaste: true,
			background: null,
			dark: this.#dark,
			cell: null,
			cellAspect: null,
			multiplexer: null,
			tsp: false,
			emoji: "conservative",
			styledUnderlines: false,
			italics: true,
			glyphs: false,
		};
	}

	async start(): Promise<void> {
		if (this.#started) return;
		this.#started = true;
		this.#writer.start({ row: 0, col: 0 }, false);
		this.#flushOutput();
	}

	async stop(): Promise<void> {
		if (!this.#started) return;
		this.#started = false;
		try {
			this.#writer.stop(false);
		} catch {
			// Best-effort restore on stop.
		}
		this.#flushOutput();
	}

	present(frame: FramePlan): number | undefined {
		const id = this.#writer.present(frame);
		this.#flushOutput();
		return id;
	}

	viewportRow(screenRow: number): number | null {
		return this.#writer.viewportRow(screenRow);
	}

	writeRaw(data: string): void {
		this.#writer.writeRaw(data);
		this.#flushOutput();
	}

	resetDisplay(): void {
		this.#writer.resetDisplay();
		this.#flushOutput();
	}

	replaysOnResize(): boolean {
		return true;
	}

	setTitle(title: string): void {
		this.#onTitle(title);
	}

	/** Feed raw UTF-8 / VT100 input bytes originating from SwiftTerm. */
	feedRawInput(data: string): void {
		if (!data) return;
		this.#decoder.process(data);
		this.#decoder.flush();
	}

	resize(columns: number, rows: number): void {
		const cols = Math.max(20, Math.floor(columns));
		const nextRows = Math.max(6, Math.floor(rows));
		if (cols === this.#columns && nextRows === this.#rows) return;
		this.#columns = cols;
		this.#rows = nextRows;
		this.#writer.resize(cols, nextRows);
		for (const listener of [...this.#resizeListeners]) listener(cols, nextRows);
	}

	setDark(dark: boolean): void {
		if (this.#dark === dark) return;
		this.#dark = dark;
		const caps = this.capabilities;
		for (const listener of [...this.#capsListeners]) listener(caps);
	}

	onInput(listener: (event: InputEvent) => void): () => void {
		this.#inputListeners.add(listener);
		return () => this.#inputListeners.delete(listener);
	}

	onResize(listener: (columns: number, rows: number) => void): () => void {
		this.#resizeListeners.add(listener);
		return () => this.#resizeListeners.delete(listener);
	}

	onCapabilities(listener: (capabilities: TerminalCapabilities) => void): () => void {
		this.#capsListeners.add(listener);
		return () => this.#capsListeners.delete(listener);
	}

	onReplay(listener: ReplayListener): () => void {
		this.#replayListeners.add(listener);
		return () => this.#replayListeners.delete(listener);
	}

	#flushOutput(): void {
		this.#flushScheduled = false;
		if (this.#pendingChunks.length === 0) return;
		const merged = this.#pendingChunks.join("");
		this.#pendingChunks = [];
		this.#onOutput(merged);
	}
}
