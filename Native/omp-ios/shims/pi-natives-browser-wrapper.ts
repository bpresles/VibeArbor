import * as upstream from "../../vendor/oh-my-pi/packages/natives/native/browser.js";
import { vfsStore } from "../src/vfs-store";

export * from "../../vendor/oh-my-pi/packages/natives/native/browser.js";

let pendingJamoOverride: number | null = null;

export function setHangulCompatJamoWidthOverride(value: number): void {
	if (upstream.isWasmLoaded()) {
		upstream.setHangulCompatJamoWidthOverride(value);
	} else {
		pendingJamoOverride = value;
	}
}

export async function initWasm(source?: unknown) {
	const bindings = await upstream.initWasm(source as any);
	if (pendingJamoOverride !== null) {
		try {
			upstream.setHangulCompatJamoWidthOverride(pendingJamoOverride);
		} catch {
			// Ignore if unavailable in this wasm build.
		}
		pendingJamoOverride = null;
	}
	return bindings;
}

export const initNativeWasm = initWasm;

/**
 * No-op on iPadOS WKWebView: compiling 100+ unused `syntect`/`two-face`
 * grammars on startup spikes `WebKit Malloc` by ~250 MB. Real code blocks
 * compile their language grammar lazily via `highlightCode(...)` on demand.
 */
export async function warmHighlighter(): Promise<undefined> {
	return undefined;
}

function approxTokens(text: unknown): number {
	if (typeof text !== "string" || !text) return 0;
	return Math.max(1, Math.ceil(text.length / 4));
}

/**
 * Pure-JS fallback for `MessageCounter` when the native Rust `tokenizers` crate
 * is omitted from the `wasm32-wasip1` target.
 */
export class MessageCounter {
	#options: Record<string, any>;
	constructor(options: Record<string, any> = {}) {
		this.#options = options;
	}
	count(message: Record<string, any>): number {
		if (!message || typeof message !== "object") return 0;
		let total = 4; // framing overhead estimate
		const content = message.content;
		if (typeof content === "string") {
			total += approxTokens(content);
		} else if (Array.isArray(content)) {
			for (const block of content) {
				if (!block || typeof block !== "object") continue;
				if (block.type === "text") total += approxTokens(block.text);
				else if (block.type === "toolCall") {
					total += approxTokens(block.name) + approxTokens(JSON.stringify(block.arguments ?? {}));
				} else if (block.type === "thinking") {
					total += approxTokens(block.thinking ?? block.text);
				} else if (block.type === "image" && typeof this.#options.image === "function") {
					total += Number(this.#options.image(block) || 0);
				}
			}
		}
		if (typeof message.summary === "string") total += approxTokens(message.summary);
		if (typeof message.command === "string") total += approxTokens(message.command);
		if (typeof message.output === "string") total += approxTokens(message.output);
		return total;
	}
}

export function countTokens(text: string): number {
	try {
		return upstream.countTokens(text);
	} catch {
		return approxTokens(text);
	}
}

const FALLBACK_EDIT_ERROR_KINDS = [
	"unseen_lines",
	"stale_tag",
	"parse",
	"ambiguous",
	"no_match",
	"invalid_range",
	"duplicate_line",
	"file_missing",
];

export function editErrorKinds(): string[] {
	if (upstream.isWasmLoaded()) {
		try {
			return upstream.editErrorKinds();
		} catch {
			// Fall through to static list if unavailable in wasm build.
		}
	}
	return FALLBACK_EDIT_ERROR_KINDS;
}

export function macOSSpellCheckerAvailable(): boolean { return false; }
export function macOSAutocorrectWord(): null { return null; }
export function macOSCheckSpelling(): unknown[] { return []; }
export function macOSSpellingGuesses(): string[] { return []; }
export function macOSFrontApp(): null { return null; }
export function isolateThreadStartsFromConsole(): boolean { return true; }
export function listAudioDevices(): { inputs: unknown[]; outputs: unknown[] } { return { inputs: [], outputs: [] }; }

function subsequenceScore(queryLower: string, targetLower: string): number {
	if (!queryLower) return 1;
	if (targetLower.startsWith(queryLower)) return 200 - targetLower.length;
	if (targetLower.includes(queryLower)) return 100 - targetLower.length;
	let qi = 0;
	let score = 0;
	let lastMatch = -2;
	for (let ti = 0; ti < targetLower.length && qi < queryLower.length; ti++) {
		if (targetLower[ti] === queryLower[qi]) {
			score += ti === lastMatch + 1 ? 5 : 1;
			lastMatch = ti;
			qi++;
		}
	}
	return qi === queryLower.length ? score : -1;
}

export async function fuzzyFind(options: {
	query: string;
	path: string;
	hidden?: boolean;
	maxResults?: number;
}): Promise<{ matches: Array<{ path: string; isDirectory: boolean; score: number }>; totalMatches: number }> {
	const root = vfsStore.resolvePath(options.path || "/workspace");
	const queryLower = (options.query ?? "").toLowerCase();
	const includeHidden = options.hidden === true;
	const maxResults = options.maxResults ?? 100;
	const matches: Array<{ path: string; isDirectory: boolean; score: number }> = [];

	const walk = (dir: string, relPrefix: string) => {
		let entries: Array<{ name: string; isDirectory(): boolean }>;
		try {
			entries = vfsStore.readdirSync(dir, { withFileTypes: true }) as Array<{ name: string; isDirectory(): boolean }>;
		} catch {
			return;
		}
		for (const entry of entries) {
			if (!entry?.name) continue;
			if (entry.name === ".git" || (!includeHidden && entry.name.startsWith("."))) continue;
			const rel = relPrefix ? `${relPrefix}/${entry.name}` : entry.name;
			const isDir = Boolean(entry.isDirectory?.());
			const score = subsequenceScore(queryLower, rel.toLowerCase());
			if (score >= 0) {
				matches.push({ path: isDir ? `${rel}/` : rel, isDirectory: isDir, score });
			}
			if (isDir) {
				walk(dir === "/" ? `/${entry.name}` : `${dir}/${entry.name}`, rel);
			}
		}
	};

	walk(root, "");
	matches.sort((a, b) => b.score - a.score || a.path.localeCompare(b.path));
	return {
		matches: matches.slice(0, maxResults),
		totalMatches: matches.length,
	};
}

export const FileType = {
	File: 1,
	Dir: 2,
	Symlink: 3,
} as const;

export type FileTypeValue = (typeof FileType)[keyof typeof FileType];

const SHELL_RESERVED_COMMAND_NAMES: string[] = [
	"if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac", "select",
	"function", "time", "coproc", "cd", "pwd", "echo", "printf", "export", "unset", "local", "declare",
	"readonly", "typeset", "set", "shopt", "source", "eval", "exec", "exit", "return", "break", "continue",
	"shift", "trap", "wait", "kill", "jobs", "fg", "bg", "umask", "ulimit", "alias", "unalias", "type",
	"command", "builtin", "hash", "help", "history", "let", "test", "true", "false", "read", "getopts",
	"pushd", "popd", "dirs", "sh", "bash", "zsh", "cat", "ls", "cp", "mv", "rm", "mkdir", "rmdir", "touch",
	"head", "tail", "grep", "find", "sed", "awk", "sort", "uniq", "wc", "cut", "tr", "xargs", "env", "which",
	"chmod", "chown", "ln", "git", "bun", "omp", "varbor",
];

const SHELL_BUILTINS: string[] = [
	"cd", "pwd", "echo", "printf", "export", "unset", "local", "declare", "readonly", "typeset", "set",
	"shopt", "source", ".", "eval", "exec", "exit", "return", "break", "continue", "shift", "trap", "wait",
	"kill", "jobs", "fg", "bg", "umask", "ulimit", "alias", "unalias", "type", "command", "builtin", "hash",
	"help", "history", "let", "test", "[", "true", "false", "read", "getopts", "pushd", "popd", "dirs", ":",
];

export function shellReservedCommandNames(): string[] {
	return [...SHELL_RESERVED_COMMAND_NAMES];
}

export function shellBuiltins(_sessionEnv?: Record<string, string>): string[] {
	return [...SHELL_BUILTINS];
}

function globPatternToRegex(pattern: string): RegExp {
	let i = 0;
	let regex = "^";
	while (i < pattern.length) {
		const ch = pattern[i]!;
		if (ch === "*") {
			if (pattern[i + 1] === "*") {
				if (pattern[i + 2] === "/") {
					regex += "(?:.*/)?";
					i += 3;
				} else {
					regex += ".*";
					i += 2;
				}
			} else {
				regex += "[^/]*";
				i += 1;
			}
		} else if (ch === "?") {
			regex += "[^/]";
			i += 1;
		} else if (ch === "{") {
			const end = pattern.indexOf("}", i + 1);
			if (end > i) {
				const alts = pattern.slice(i + 1, end).split(",").map(s => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
				regex += `(?:${alts.join("|")})`;
				i = end + 1;
			} else {
				regex += "\\{";
				i += 1;
			}
		} else if (ch === "[") {
			const end = pattern.indexOf("]", i + 1);
			if (end > i) {
				regex += pattern.slice(i, end + 1);
				i = end + 1;
			} else {
				regex += "\\[";
				i += 1;
			}
		} else {
			regex += ch.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
			i += 1;
		}
	}
	regex += "$";
	return new RegExp(regex);
}

function compileExcludeMatchers(excludes: readonly string[] | undefined): Array<{ anchored: boolean; re: RegExp }> {
	if (!Array.isArray(excludes) || excludes.length === 0) return [];
	return excludes.map(raw => {
		const anchored = raw.startsWith("/");
		const clean = anchored ? raw.slice(1) : raw;
		return { anchored, re: globPatternToRegex(clean) };
	});
}

function isExcludedPath(
	rel: string,
	name: string,
	matchers: ReadonlyArray<{ anchored: boolean; re: RegExp }>,
): boolean {
	for (const m of matchers) {
		if (m.anchored) {
			if (m.re.test(rel)) return true;
		} else if (m.re.test(name) || m.re.test(rel)) {
			return true;
		}
	}
	return false;
}

export async function glob(
	options: {
		pattern: string;
		path: string;
		fileType?: FileTypeValue;
		recursive?: boolean;
		hidden?: boolean;
		maxResults?: number;
		sortByMtime?: boolean;
		includeNodeModules?: boolean;
		exclude?: string[];
		signal?: { aborted?: boolean };
	},
	onMatch?: ((error: Error | null, match: { path: string; fileType: FileTypeValue; mtime?: number; size?: number }) => void) | null,
): Promise<{
	matches: Array<{ path: string; fileType: FileTypeValue; mtime?: number; size?: number }>;
	totalMatches: number;
}> {
	const root = vfsStore.resolvePath(options.path || "/workspace");
	const rawPattern = (options.pattern || "*").replace(/^\/+/, "");
	const recursive = options.recursive ?? true;
	const effectivePattern = !rawPattern.includes("/") && recursive ? `**/${rawPattern}` : rawPattern;
	const matcher = globPatternToRegex(effectivePattern);
	const includeHidden = options.hidden === true;
	const includeNodeModules = options.includeNodeModules === true || rawPattern.includes("node_modules");
	const excludeMatchers = compileExcludeMatchers(options.exclude);
	const maxResults = typeof options.maxResults === "number" && options.maxResults >= 0 ? options.maxResults : Number.POSITIVE_INFINITY;
	const matches: Array<{ path: string; fileType: FileTypeValue; mtime?: number; size?: number }> = [];

	const walk = (dir: string, relPrefix: string) => {
		if (options.signal?.aborted) return;
		if (!options.sortByMtime && matches.length >= maxResults) return;
		let entries: Array<{ name: string; isDirectory(): boolean; isSymbolicLink?(): boolean }>;
		try {
			entries = vfsStore.readdirSync(dir, { withFileTypes: true }) as Array<{
				name: string;
				isDirectory(): boolean;
				isSymbolicLink?(): boolean;
			}>;
		} catch {
			return;
		}
		for (const entry of entries) {
			if (options.signal?.aborted) return;
			if (!options.sortByMtime && matches.length >= maxResults) return;
			const name = entry?.name;
			if (!name) continue;
			if (name === ".git" && !includeHidden) continue;
			if (!includeHidden && name.startsWith(".")) continue;
			if (!includeNodeModules && name === "node_modules") continue;

			const rel = relPrefix ? `${relPrefix}/${name}` : name;
			if (isExcludedPath(rel, name, excludeMatchers)) continue;

			const full = dir === "/" ? `/${name}` : `${dir}/${name}`;
			const isSymlink = Boolean(entry.isSymbolicLink?.());
			const isDir = Boolean(entry.isDirectory?.());
			const fType: FileTypeValue = isSymlink ? FileType.Symlink : isDir ? FileType.Dir : FileType.File;

			if ((options.fileType === undefined || options.fileType === fType) && matcher.test(rel)) {
				const st = vfsStore.peekStatSync(full);
				const item = {
					path: rel,
					fileType: fType,
					...(st?.mtimeMs !== undefined ? { mtime: st.mtimeMs } : {}),
					...(fType === FileType.File && st?.size !== undefined ? { size: st.size } : {}),
				};
				matches.push(item);
				if (!options.sortByMtime) onMatch?.(null, item);
			}

			if (isDir && (recursive || rawPattern.includes("/"))) {
				walk(full, rel);
			}
		}
	};

	walk(root, "");
	if (options.sortByMtime) {
		matches.sort((a, b) => (b.mtime ?? 0) - (a.mtime ?? 0));
		const sliced = Number.isFinite(maxResults) ? matches.slice(0, maxResults) : matches;
		for (const item of sliced) onMatch?.(null, item);
		return { matches: sliced, totalMatches: sliced.length };
	}
	return { matches, totalMatches: matches.length };
}

const WORKSPACE_PRUNED_DIRS = new Set([
	"node_modules",
	".git",
	"dist",
	"target",
	".next",
	".cache",
	"build",
	"DerivedData",
	".build",
]);

export async function listWorkspace(options: {
	path: string;
	maxDepth: number;
	hidden?: boolean;
	gitignore?: boolean;
	pruneExcludedDirs?: boolean;
	collectAgentsMd?: boolean;
	reportDirectoryErrors?: boolean;
	signal?: { aborted?: boolean };
}): Promise<{
	entries: Array<{ path: string; fileType: FileTypeValue; mtime?: number; size?: number }>;
	agentsMdFiles: string[];
	truncated: boolean;
	unreadableDirectories: Array<{ path: string; message: string }>;
}> {
	const root = vfsStore.resolvePath(options.path || "/workspace");
	const maxDepth = Math.max(0, Math.floor(options.maxDepth ?? 1));
	const includeHidden = options.hidden === true;
	const prune = options.pruneExcludedDirs !== false;
	const collectAgentsMd = options.collectAgentsMd === true;
	const entries: Array<{ path: string; fileType: FileTypeValue; mtime?: number; size?: number }> = [];
	const agentsMdFiles: string[] = [];
	const unreadableDirectories: Array<{ path: string; message: string }> = [];
	const maxWalkDepth = collectAgentsMd ? Math.max(maxDepth, 4) : maxDepth;

	const walk = (dir: string, relPrefix: string, depth: number) => {
		if (options.signal?.aborted || depth > maxWalkDepth) return;
		let dirEntries: Array<{ name: string; isDirectory(): boolean; isSymbolicLink?(): boolean }>;
		try {
			dirEntries = vfsStore.readdirSync(dir, { withFileTypes: true }) as Array<{
				name: string;
				isDirectory(): boolean;
				isSymbolicLink?(): boolean;
			}>;
		} catch (err) {
			if (options.reportDirectoryErrors) {
				unreadableDirectories.push({
					path: relPrefix || ".",
					message: err instanceof Error ? err.message : String(err),
				});
			}
			return;
		}

		for (const entry of dirEntries) {
			if (options.signal?.aborted) return;
			const name = entry?.name;
			if (!name) continue;
			const isSymlink = Boolean(entry.isSymbolicLink?.());
			const isDir = Boolean(entry.isDirectory?.());
			const rel = relPrefix ? `${relPrefix}/${name}` : name;
			const full = dir === "/" ? `/${name}` : `${dir}/${name}`;

			if (collectAgentsMd && !isDir && name === "AGENTS.md" && depth <= 4 && agentsMdFiles.length < 200) {
				agentsMdFiles.push(rel);
			}

			if (!includeHidden && name.startsWith(".")) continue;
			if (prune && isDir && WORKSPACE_PRUNED_DIRS.has(name)) continue;

			if (depth <= maxDepth) {
				const fType: FileTypeValue = isSymlink ? FileType.Symlink : isDir ? FileType.Dir : FileType.File;
				const st = vfsStore.peekStatSync(full);
				entries.push({
					path: rel,
					fileType: fType,
					...(st?.mtimeMs !== undefined ? { mtime: st.mtimeMs } : {}),
					...(fType === FileType.File && st?.size !== undefined ? { size: st.size } : {}),
				});
			}

			if (isDir && depth < maxWalkDepth) {
				walk(full, rel, depth + 1);
			}
		}
	};

	if (maxWalkDepth >= 1) {
		walk(root, "", 1);
	}

	return {
		entries,
		agentsMdFiles,
		truncated: false,
		unreadableDirectories,
	};
}

function hashTag4Hex(text: string): string {
	let h = 0x811c9dc5;
	for (let i = 0; i < text.length; i++) {
		h ^= text.charCodeAt(i);
		h = Math.imul(h, 0x01000193);
	}
	return (h >>> 0).toString(16).padStart(8, "0").slice(0, 4);
}

interface EditSnapshotRecord {
	hash: string;
	text: string | null;
	seen: Set<number>;
	hasSeenProvenance: boolean;
}

export class EditStore {
	#byPath = new Map<string, EditSnapshotRecord[]>();
	#closed = false;

	recordSnapshot(absolutePath: string, text: string, seenLines?: number[] | null): string {
		const normalized = text.replace(/\r\n/g, "\n");
		const hash = hashTag4Hex(normalized);
		if (this.#closed) return hash;
		const history = this.#byPath.get(absolutePath) ?? [];
		const seen = new Set<number>();
		let hasSeenProvenance = false;
		if (Array.isArray(seenLines)) {
			hasSeenProvenance = true;
			for (const n of seenLines) {
				if (Number.isFinite(n)) seen.add(n);
			}
		}
		history.push({ hash, text: normalized, seen, hasSeenProvenance });
		this.#byPath.set(absolutePath, history);
		return hash;
	}

	recordSnapshotFile(absolutePath: string, seenLines?: number[] | null): string | null {
		if (this.#closed) return null;
		try {
			const st = vfsStore.statSync(absolutePath);
			if (!st || st.isDirectory() || st.size > 64 * 1024 * 1024) return null;
			const content = vfsStore.readFileSync(absolutePath, "utf8") as string;
			if (st.size > 4 * 1024 * 1024) {
				const hash = hashTag4Hex(content.replace(/\r\n/g, "\n"));
				const history = this.#byPath.get(absolutePath) ?? [];
				history.push({ hash, text: null, seen: new Set(seenLines ?? []), hasSeenProvenance: Array.isArray(seenLines) });
				this.#byPath.set(absolutePath, history);
				return hash;
			}
			return this.recordSnapshot(absolutePath, content, seenLines);
		} catch {
			return null;
		}
	}

	recordSeenLines(absolutePath: string, tag: string, lines: number[]): void {
		if (this.#closed || !Array.isArray(lines)) return;
		const history = this.#byPath.get(absolutePath);
		if (!history) return;
		const entry = [...history].reverse().find(r => r.hash === tag);
		if (!entry) return;
		entry.hasSeenProvenance = true;
		for (const line of lines) {
			if (Number.isFinite(line)) entry.seen.add(line);
		}
	}

	recordSeenLinesFromBody(absolutePath: string, tag: string, body: string): void {
		if (this.#closed || typeof body !== "string") return;
		const lines: number[] = [];
		for (const row of body.split("\n")) {
			const m = /^(\d+):[0-9a-fA-F]+\|/.exec(row);
			if (m) lines.push(Number.parseInt(m[1]!, 10));
		}
		if (lines.length > 0) this.recordSeenLines(absolutePath, tag, lines);
	}

	headText(absolutePath: string): string | null {
		return this.#byPath.get(absolutePath)?.at(-1)?.text ?? null;
	}

	headHash(absolutePath: string): string | null {
		return this.#byPath.get(absolutePath)?.at(-1)?.hash ?? null;
	}

	byHashText(absolutePath: string, hash: string): string | null {
		const history = this.#byPath.get(absolutePath);
		if (!history) return null;
		return [...history].reverse().find(r => r.hash === hash)?.text ?? null;
	}

	seenLines(absolutePath: string, hash: string): number[] | null {
		const history = this.#byPath.get(absolutePath);
		if (!history) return null;
		const entry = [...history].reverse().find(r => r.hash === hash);
		if (!entry || !entry.hasSeenProvenance) return null;
		return [...entry.seen].sort((a, b) => a - b);
	}

	invalidate(absolutePath: string): void {
		this.#byPath.delete(absolutePath);
	}

	relocate(from: string, to: string): void {
		const existing = this.#byPath.get(from);
		if (!existing) return;
		this.#byPath.delete(from);
		this.#byPath.set(to, existing);
	}

	clear(): void {
		this.#byPath.clear();
	}

	close(): void {
		this.#closed = true;
		this.#byPath.clear();
	}
}

export function truncateToTokens(input: string, maxTokens: number): number {
	if (typeof input !== "string" || maxTokens <= 0) return 0;
	const maxChars = Math.floor(maxTokens * 4);
	if (input.length <= maxChars) return input.length;
	let end = maxChars;
	if (end > 0 && end < input.length) {
		const code = input.charCodeAt(end - 1);
		if (code >= 0xd800 && code <= 0xdbff) end -= 1;
	}
	return Math.max(0, end);
}

export function extractInlineSloppyRegions(_text: string): Array<{ start: number; end: number; payload: string }> {
	return [];
}

export async function warmBlockParse(_options: unknown): Promise<undefined> {
	return undefined;
}

export function enclosingBlockBoundaries(_options: unknown): number[] | null {
	return null;
}

export function repairHeredocContinuations(_script: string): string | null {
	return null;
}

export function editAutoGeneratedMessage(_absolutePath: string, _displayPath: string): string | null {
	return null;
}

export function listProcessesWithEnvPrefix(_name: string, _prefix: string): unknown[] {
	return [];
}

export function processInfo(_pids: number[]): unknown[] {
	return [];
}

export function killProcessFamily(_pids: number[]): number {
	return 0;
}

export function hasSeccompTracking(): boolean {
	return false;
}

const heldFileLocks = new Set<string>();

export class FileLock {
	readonly #path: string;
	#acquired: boolean;

	private constructor(lockPath: string, acquired: boolean) {
		this.#path = lockPath;
		this.#acquired = acquired;
	}

	static tryAcquire(lockPath: string): FileLock {
		if (heldFileLocks.has(lockPath)) {
			return new FileLock(lockPath, false);
		}
		heldFileLocks.add(lockPath);
		return new FileLock(lockPath, true);
	}

	static isHeld(lockPath: string): boolean {
		return heldFileLocks.has(lockPath);
	}

	get acquired(): boolean {
		return this.#acquired;
	}

	release(): void {
		if (!this.#acquired) return;
		this.#acquired = false;
		heldFileLocks.delete(this.#path);
	}
}
