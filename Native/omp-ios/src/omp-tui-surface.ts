import { jsx } from "@oh-my-pi/pi-tui/jsx-runtime";
import { signal } from "@oh-my-pi/pi-tui/reactive";
import { createSurface, type Surface } from "@oh-my-pi/pi-tui/surface";
import { TermBackend } from "@oh-my-pi/pi-tui/term/backend";
import { loadThemeSync } from "@oh-my-pi/pi-tui/theme/loader";
import type { ResolvedTheme } from "@oh-my-pi/pi-tui/theme/theme";
import type { KeyEvent, TextEdit } from "@oh-my-pi/pi-tui/events";
import { SwiftTermDriver } from "./swiftterm-driver";

export type TUIEntry =
	| { id: string; kind: "user"; text: string }
	| { id: string; kind: "assistant"; text: string; streaming?: boolean }
	| { id: string; kind: "tool"; name: string; status: "running" | "done" | "error"; summary: string; diff?: string }
	| { id: string; kind: "system"; text: string };

export interface OmpTUISurfaceCallbacks {
	onSubmit: (text: string) => void;
	onCancel: () => void;
	onClear: () => void;
	onExit: () => void;
	onPermissionReply: (decision: "allowOnce" | "allowSession" | "deny") => void;
	onOutput: (ansi: string) => void;
	onTitle?: (title: string) => void;
}

/**
 * Mounts a real upstream `@oh-my-pi/pi-tui` `Surface` + `TermBackend` on top of
 * `SwiftTermDriver`, sharing reactive state with the `Agent` session.
 */
const SLASH_COMMANDS = ["/help", "/clear", "/status", "/theme", "/exit"] as const;

export class OmpTUISurface {
	readonly driver: SwiftTermDriver;
	#backend: TermBackend | null = null;
	#surface: Surface | null = null;
	#callbacks: OmpTUISurfaceCallbacks;
	#running = false;
	#theme: ResolvedTheme;
	#completionIndex = -1;
	#completionSeed = "";

	readonly entries = signal<readonly TUIEntry[]>([]);
	readonly status = signal<string>("idle");
	readonly modelLabel = signal<string>("unconfigured");
	readonly worktreeLabel = signal<string>("/workspace");
	readonly dark = signal<boolean>(true);
	readonly permissionText = signal<string | null>(null);
	readonly draft = signal<string>("");
	readonly cursor = signal<number>(0);
	readonly workspaceFiles = signal<readonly string[]>([]);

	constructor(callbacks: OmpTUISurfaceCallbacks, initialDark = true, columns = 100, rows = 30) {
		this.#callbacks = callbacks;
		this.dark.set(initialDark);
		this.#theme = loadThemeSync(initialDark ? "dark" : "light", { depth: "truecolor" });
		this.driver = new SwiftTermDriver({
			columns,
			rows,
			dark: initialDark,
			onOutput: callbacks.onOutput,
			onTitle: callbacks.onTitle,
		});
	}

	get isRunning(): boolean {
		return this.#running;
	}

	setMetadata(modelLabel: string, worktreeLabel: string): void {
		if (modelLabel) this.modelLabel.set(modelLabel);
		if (worktreeLabel) this.worktreeLabel.set(worktreeLabel);
	}

	setWorkspaceFiles(files: readonly string[]): void {
		this.workspaceFiles.set(files.slice(0, 500));
	}

	#computeCompletions(text: string): { tokenStart: number; prefix: string; matches: string[] } {
		if (!text) return { tokenStart: 0, prefix: "", matches: [] };
		// Slash command completion when draft starts with "/".
		if (text.startsWith("/") && !text.includes(" ")) {
			const lower = text.toLowerCase();
			const matches = SLASH_COMMANDS.filter(cmd => cmd.startsWith(lower));
			return { tokenStart: 0, prefix: text, matches: [...matches] };
		}
		// @file completion on trailing token starting with "@".
		const lastSpace = Math.max(text.lastIndexOf(" "), text.lastIndexOf("\t"));
		const tokenStart = lastSpace + 1;
		const token = text.slice(tokenStart);
		if (token.startsWith("@")) {
			const query = token.slice(1).toLowerCase();
			const matches = this.workspaceFiles()
				.filter(file => !query || file.toLowerCase().includes(query) || file.toLowerCase().startsWith(query))
				.sort((a, b) => {
					const aStarts = a.toLowerCase().startsWith(query) ? 0 : 1;
					const bStarts = b.toLowerCase().startsWith(query) ? 0 : 1;
					return aStarts - bStarts || a.localeCompare(b);
				})
				.slice(0, 20)
				.map(file => `@${file}`);
			return { tokenStart, prefix: token, matches };
		}
		return { tokenStart: text.length, prefix: "", matches: [] };
	}

	#computeGhost(): string | undefined {
		const text = this.draft();
		if (this.cursor() !== text.length || !text) return undefined;
		const { prefix, matches } = this.#computeCompletions(text);
		if (matches.length === 0) return undefined;
		const first = matches[0]!;
		if (first.toLowerCase().startsWith(prefix.toLowerCase()) && first.length > prefix.length) {
			return first.slice(prefix.length);
		}
		return undefined;
	}

	setDark(dark: boolean): void {
		this.dark.set(dark);
		this.#theme = loadThemeSync(dark ? "dark" : "light", { depth: "truecolor" });
		this.driver.setDark(dark);
		this.#backend?.requestRender();
	}

	appendSystem(text: string): void {
		this.entries.set([...this.entries(), { id: `sys-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`, kind: "system", text }]);
	}

	async start(columns?: number, rows?: number, dark?: boolean): Promise<void> {
		if (typeof dark === "boolean") this.setDark(dark);
		if (typeof columns === "number" && typeof rows === "number") {
			this.driver.resize(columns, rows);
		}
		if (this.#running) {
			this.#backend?.renderNow();
			return;
		}
		this.#running = true;

		if (!this.#surface) {
			this.#surface = createSurface(() => {
				const editorNode = jsx("editor", {
					key: "omp-composer",
					prompt: "❯ ",
					placeholder: "Ask oh-my-pi… (/help, @file, Tab to complete)",
					text: () => this.draft(),
					cursor: () => this.cursor(),
					ghost: () => this.#computeGhost(),
					onEdit: (event: TextEdit) => {
						const cur = this.draft();
						if (event.len !== cur.length) return;
						const next = cur.slice(0, event.from) + event.text + cur.slice(event.to);
						this.#completionIndex = -1;
						this.#completionSeed = "";
						this.draft.set(next);
						this.cursor.set(Math.max(0, Math.min(next.length, event.cursor)));
					},
					onKey: (key: KeyEvent) => this.#handleEditorKey(key),
				});

				const header = jsx("col", {
					key: "omp-header",
					children: [
						jsx("row", {
							key: "omp-header-row",
							justify: "between",
							children: [
								jsx("text", {
									key: "omp-brand",
									tone: "accent",
									text: () => `oh-my-pi v19.8.15 · ${this.modelLabel()} · wasm32-wasip1`,
								}),
								jsx("badge", {
									key: "omp-state",
									tone: () => (this.status() === "running" ? "warning" : this.status() === "error" ? "error" : "success"),
									text: () => `${this.status()}`,
								}),
							],
						}),
						jsx("text", {
							key: "omp-wt",
							tone: "muted",
							truncate: "middle",
							text: () => `worktree: ${this.worktreeLabel()} · /help · Ctrl+D exit`,
						}),
						jsx("rule", { key: "omp-header-rule" }),
					],
				});

				const body = () => {
					const items = this.entries();
					if (items.length === 0) {
						return [
							jsx("card", {
								key: "omp-welcome",
								head: "oh-my-pi v19.8.15 (VibeArbor B2)",
								meta: "WKWebView JIT + pi_natives.wasm32-wasip1",
								status: "done",
								children: jsx("md", {
									key: "omp-welcome-md",
									text: "Connected to the real upstream `@oh-my-pi/pi-agent-core` & `@oh-my-pi/pi-tui` engine.\n\n- Type a prompt and press **Enter** to stream (or steer mid-turn).\n- Commands: `/help`, `/clear`, `/status`, `/theme`, `/exit`.\n- Press **Ctrl+C** to cancel (or exit when idle), **Ctrl+D** to return to shell.",
								}),
							}),
						];
					}
					return items.map(entry => this.#renderEntry(entry));
				};

				const dock = () => {
					const nodes: any[] = [jsx("rule", { key: "omp-dock-rule" })];
					const perm = this.permissionText();
					if (perm) {
						nodes.push(
							jsx("card", {
								key: "omp-permission",
								head: "Permission Required",
								status: "pending",
								children: jsx("text", {
									key: "omp-perm-text",
									tone: "warning",
									text: `${perm}  [A] Allow once · [S] Allow session · [D] Deny`,
								}),
							}),
						);
					}
					nodes.push(editorNode);
					return nodes;
				};

				return {
					main: () => [header, ...body()],
					dock,
					holdDock: () => true,
				};
			});

			// Focus composer editor node once mounted.
			const dockNodes = this.#surface.dock();
			const editor = dockNodes[dockNodes.length - 1] ?? null;
			this.#surface.focus(editor);
		}

		this.#backend = new TermBackend({
			surface: this.#surface,
			driver: this.driver,
			theme: () => this.#theme,
			screen: () => "fullscreen",
			onKey: (key: KeyEvent) => this.#handleGlobalKey(key),
		});

		await this.driver.start();
		this.#backend.start();
		this.#backend.renderNow();
	}

	async stop(): Promise<void> {
		if (!this.#running) return;
		this.#running = false;
		this.#backend?.stop();
		this.#backend = null;
		await this.driver.stop();
	}

	feedRawInput(data: string): void {
		if (!this.#running) return;
		this.driver.feedRawInput(data);
		this.#backend?.presentPending();
	}

	resize(columns: number, rows: number): void {
		this.driver.resize(columns, rows);
		this.#backend?.requestRender();
	}

	renderNow(): void {
		this.#backend?.renderNow();
	}

	#renderEntry(entry: TUIEntry) {
		switch (entry.kind) {
			case "user":
				return jsx("card", {
					key: entry.id,
					head: "You",
					tone: "accent",
					children: jsx("text", { key: `${entry.id}-t`, text: entry.text }),
				});
			case "assistant":
				return jsx("card", {
					key: entry.id,
					head: entry.streaming ? "oh-my-pi (streaming…)" : "oh-my-pi",
					status: entry.streaming ? "running" : "done",
					children: jsx("md", { key: `${entry.id}-md`, text: entry.text || "…" }),
				});
			case "tool":
				return jsx("card", {
					key: entry.id,
					head: entry.name,
					status: entry.status,
					meta: entry.summary.slice(0, 80),
					children: entry.diff
						? jsx("diff", { key: `${entry.id}-diff`, text: entry.diff, mode: "unified" })
						: jsx("text", { key: `${entry.id}-sum`, text: entry.summary || entry.status }),
				});
			case "system":
				return jsx("text", { key: entry.id, tone: "muted", text: entry.text });
		}
	}

	#handleGlobalKey(key: KeyEvent): boolean {
		const perm = this.permissionText();
		if (perm) {
			const lower = key.id.toLowerCase();
			if (lower === "a" || lower === "shift+a") { this.#callbacks.onPermissionReply("allowOnce"); return true; }
			if (lower === "s" || lower === "shift+s") { this.#callbacks.onPermissionReply("allowSession"); return true; }
			if (lower === "d" || lower === "shift+d" || lower === "escape") { this.#callbacks.onPermissionReply("deny"); return true; }
		}
		if (key.id === "ctrl+d") {
			this.#callbacks.onExit();
			return true;
		}
		if (key.id === "ctrl+c") {
			if (this.status() === "running" || perm) {
				this.#callbacks.onCancel();
			} else {
				this.#callbacks.onExit();
			}
			return true;
		}
		return false;
	}

	#handleEditorKey(key: KeyEvent): boolean {
		if (this.#handleGlobalKey(key)) return true;
		if (key.id === "tab") {
			const cur = this.draft();
			const seed = this.#completionIndex >= 0 ? this.#completionSeed : cur;
			const { tokenStart, matches } = this.#computeCompletions(seed);
			if (matches.length === 0) return true;
			if (this.#completionIndex < 0) {
				this.#completionSeed = cur;
				this.#completionIndex = 0;
				if (matches.length > 1) {
					this.appendSystem(`Completions: ${matches.slice(0, 8).join("  ")}`);
				}
			} else {
				this.#completionIndex = (this.#completionIndex + 1) % matches.length;
			}
			const chosen = matches[this.#completionIndex]!;
			const next = seed.slice(0, tokenStart) + chosen;
			this.draft.set(next);
			this.cursor.set(next.length);
			return true;
		}
		if (key.id === "right" && this.cursor() === this.draft().length) {
			const ghost = this.#computeGhost();
			if (ghost) {
				const next = this.draft() + ghost;
				this.#completionIndex = -1;
				this.#completionSeed = "";
				this.draft.set(next);
				this.cursor.set(next.length);
				return true;
			}
		}
		if (key.id === "enter") {
			const text = this.draft().trim();
			this.#completionIndex = -1;
			this.#completionSeed = "";
			this.draft.set("");
			this.cursor.set(0);
			if (!text) return true;
			this.#handleSubmitOrCommand(text);
			return true;
		}
		return false;
	}

	#handleSubmitOrCommand(text: string): void {
		if (text.startsWith("/")) {
			const cmd = text.split(/\s+/)[0]!.toLowerCase();
			switch (cmd) {
				case "/help":
					this.appendSystem("Commands: /help · /clear · /status · /theme · /exit  |  Keys: Enter send/steer · Ctrl+C cancel · Ctrl+D exit");
					return;
				case "/clear":
					this.#callbacks.onClear();
					return;
				case "/status":
					this.appendSystem(`Status: ${this.status()} · model=${this.modelLabel()} · worktree=${this.worktreeLabel()} · runtime=oh-my-pi 19.8.15 (wasm32-wasip1)`);
					return;
				case "/theme":
					this.setDark(!this.dark());
					this.appendSystem(`Theme switched to ${this.dark() ? "dark" : "light"}.`);
					return;
				case "/exit":
				case "/quit":
					this.#callbacks.onExit();
					return;
				default:
					this.appendSystem(`Unknown command: ${cmd}. Try /help.`);
					return;
			}
		}
		this.#callbacks.onSubmit(text);
	}
}
