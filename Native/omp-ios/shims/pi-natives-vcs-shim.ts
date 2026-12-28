import {
	getDefaultHostBridge,
	onDefaultHostBridgeChange,
	type HostBridge,
	type OmpVcsSnapshot,
	type VcsGitResult,
} from "../src/host-bridge";
import { getVfsBridgeConfig, vfsStore } from "../src/vfs-store";
import { Buffer } from "./node-buffer";

export interface VcsGitDiscoverOptions {
	gitDirs?: boolean;
}

export interface VcsGitRepoInfo {
	repoRoot: string;
	gitEntryPath: string;
	gitDir: string;
	commonDir: string;
	headPath: string;
	isReftable: boolean;
}

export interface VcsHeadState {
	kind: string;
	refName?: string;
	branch?: string;
	commit?: string;
}

export interface VcsLinkedWorktree {
	root: string;
	primaryRoot: string;
}

export interface VcsStatusSummary {
	staged: number;
	unstaged: number;
	untracked: number;
}

export interface VcsWorktreeEntry {
	path: string;
	head?: string;
	branch?: string;
	detached: boolean;
}

export interface VcsWorktreeAddResult {
	clonedWith?: unknown;
	cloneError?: string;
}

export interface VcsLogEntry {
	sha: string;
	shortSha: string;
	authorName: string;
	date: string;
	subject: string;
}

export interface VcsCommitDetails {
	sha: string;
	shortSha: string;
	authorName: string;
	authorEmail: string;
	date: string;
	subject: string;
	body: string;
	parents: string[];
	files: Array<{ path: string; status: string }>;
}

export interface VcsNumstatEntry {
	path: string;
	added?: number;
	removed?: number;
	skipped: boolean;
}

export interface VcsShowResult {
	data: Buffer;
	truncated: boolean;
}

export interface VcsError extends Error {
	name: "VcsError";
	code: string;
	exitCode: number;
	stdout: string;
	stderr: string;
}

const textEncoder = new TextEncoder();

export type VcsSyncSnapshotFallback = (worktreeRoot: string) => OmpVcsSnapshot | null;

let cachedSnapshot: OmpVcsSnapshot | null = null;
let snapshotNegativeMiss = false;
let customSyncFallback: VcsSyncSnapshotFallback | null = null;
let explicitBridge: HostBridge | null = null;
let unsubSnapshotListener: (() => void) | null = null;

function bindBridgeSnapshotListener(bridge: HostBridge): void {
	unsubSnapshotListener?.();
	unsubSnapshotListener = bridge.onVcsSnapshot(snapshot => {
		updateVcsSnapshot(snapshot);
	});
}

bindBridgeSnapshotListener(getDefaultHostBridge());
onDefaultHostBridgeChange(bridge => {
	if (!explicitBridge) bindBridgeSnapshotListener(bridge);
});

function activeBridge(): HostBridge {
	return explicitBridge ?? getDefaultHostBridge();
}

export function setVcsBridge(bridge: HostBridge | null): void {
	explicitBridge = bridge;
	bindBridgeSnapshotListener(bridge ?? getDefaultHostBridge());
}

export function setVcsSyncFallback(fn: VcsSyncSnapshotFallback | null): void {
	customSyncFallback = fn;
	snapshotNegativeMiss = false;
}

export function updateVcsSnapshot(snapshot: OmpVcsSnapshot | null): void {
	cachedSnapshot = snapshot;
	snapshotNegativeMiss = false;
}

export function resetVcsForTest(): void {
	cachedSnapshot = null;
	snapshotNegativeMiss = false;
	customSyncFallback = null;
	explicitBridge = null;
	bindBridgeSnapshotListener(getDefaultHostBridge());
}

function vcsError(code: string, message: string, exitCode = 1, stdout = "", stderr = message): VcsError {
	const err = new Error(message) as VcsError;
	err.name = "VcsError";
	err.code = code;
	err.exitCode = exitCode;
	err.stdout = stdout;
	err.stderr = stderr;
	return err;
}

export function isVcsError(error: unknown): error is VcsError {
	return error instanceof Error && error.name === "VcsError";
}

export function isEmptyCherryPick(error: unknown): boolean {
	return isVcsError(error) && error.code === "EmptyCherryPick";
}

function normalizePosix(input: string): string {
	const resolved = vfsStore.resolvePath(input);
	return resolved.length > 1 && resolved.endsWith("/") ? resolved.slice(0, -1) : resolved;
}

function parentPosix(dir: string): string | null {
	if (dir === "/" || !dir) return null;
	const idx = dir.lastIndexOf("/");
	return idx <= 0 ? "/" : dir.slice(0, idx);
}

function joinPosix(base: string, rel: string): string {
	if (!rel) return base;
	if (rel.startsWith("/")) return normalizePosix(rel);
	const combined = base === "/" ? `/${rel}` : `${base}/${rel}`;
	const out: string[] = [];
	for (const seg of combined.split("/")) {
		if (!seg || seg === ".") continue;
		if (seg === "..") {
			if (out.length > 0) out.pop();
		} else {
			out.push(seg);
		}
	}
	return `/${out.join("/")}`;
}

function isWithinRoot(root: string, target: string): boolean {
	const r = normalizePosix(root);
	const t = normalizePosix(target);
	return t === r || t.startsWith(r === "/" ? "/" : `${r}/`);
}

function vcsSnapshotUrlFromVfsBase(vfsBaseUrl: string): string {
	if (vfsBaseUrl.endsWith("/vfs")) {
		return `${vfsBaseUrl.slice(0, -4)}/vcs/snapshot`;
	}
	try {
		return new URL("/_va_bridge/vcs/snapshot", vfsBaseUrl).href;
	} catch {
		return "vibearbor-omp://local/_va_bridge/vcs/snapshot";
	}
}

function fetchSnapshotSync(worktreeRoot: string): OmpVcsSnapshot | null {
	if (snapshotNegativeMiss) return null;

	if (customSyncFallback) {
		const res = customSyncFallback(worktreeRoot);
		if (res) {
			cachedSnapshot = res;
			return res;
		}
		snapshotNegativeMiss = true;
		return null;
	}

	const { token, baseUrl } = getVfsBridgeConfig();
	// Short-circuit immediately when bridgeToken is empty (zero unauthenticated sync XHRs).
	if (!token) return null;

	const XHR = (globalThis as any).XMLHttpRequest;
	if (typeof XHR !== "function") return null;

	try {
		const xhr = new XHR();
		xhr.open("GET", vcsSnapshotUrlFromVfsBase(baseUrl), false);
		xhr.setRequestHeader("X-VA-Bridge-Token", token);
		xhr.send(null);
		if (xhr.status === 404) {
			snapshotNegativeMiss = true;
			return null;
		}
		if (xhr.status < 200 || xhr.status >= 300) return null;
		const parsed = JSON.parse(typeof xhr.responseText === "string" ? xhr.responseText : "");
		if (!parsed || typeof parsed !== "object" || typeof parsed.repoRoot !== "string") {
			return null;
		}
		const snap = parsed as OmpVcsSnapshot;
		cachedSnapshot = snap;
		return snap;
	} catch {
		return null;
	}
}

export function getVcsSnapshot(dir?: string): OmpVcsSnapshot | null {
	const snap = cachedSnapshot ?? fetchSnapshotSync(dir ? normalizePosix(dir) : vfsStore.getRootAliases().worktreeRoot);
	if (!snap) return null;
	if (!dir) return snap;
	const norm = normalizePosix(dir);
	if (isWithinRoot(snap.repoRoot, norm)) return snap;
	if (Array.isArray(snap.worktrees) && snap.worktrees.some(wt => isWithinRoot(wt.path, norm))) {
		return snap;
	}
	return null;
}

export async function refreshVcsSnapshot(worktreeRoot?: string, signal?: AbortSignal): Promise<OmpVcsSnapshot | null> {
	const root = worktreeRoot ? normalizePosix(worktreeRoot) : vfsStore.getRootAliases().worktreeRoot;
	const snapshot = await activeBridge().vcsRefresh(root, signal);
	updateVcsSnapshot(snapshot);
	return snapshot;
}

function tryStatVfs(filePath: string) {
	try {
		return vfsStore.peekStatSync(filePath);
	} catch {
		return null;
	}
}

function tryReadVfsText(filePath: string): string | null {
	const peeked = vfsStore.peekReadFileUtf8Sync(filePath);
	if (peeked !== null) return peeked;
	try {
		return String(vfsStore.readFileSync(filePath, "utf8"));
	} catch {
		return null;
	}
}

function discoverVfsGitInfo(dir: string): VcsGitRepoInfo | null {
	let cur: string | null = normalizePosix(dir);
	while (cur) {
		const gitEntryPath = joinPosix(cur, ".git");
		const stat = tryStatVfs(gitEntryPath);
		if (stat) {
			if (stat.isDirectory()) {
				const reftableStat = tryStatVfs(joinPosix(gitEntryPath, "reftable"));
				return {
					repoRoot: cur,
					gitEntryPath,
					gitDir: gitEntryPath,
					commonDir: gitEntryPath,
					headPath: joinPosix(gitEntryPath, "HEAD"),
					isReftable: Boolean(reftableStat?.isDirectory()),
				};
			}
			if (stat.isFile()) {
				const content = tryReadVfsText(gitEntryPath);
				const match = content ? /^gitdir:\s*(.+)$/m.exec(content.trim()) : null;
				if (match?.[1]) {
					const gitDir = joinPosix(cur, match[1].trim());
					const commonRel = tryReadVfsText(joinPosix(gitDir, "commondir"))?.trim();
					const commonDir = commonRel ? joinPosix(gitDir, commonRel) : gitDir;
					const reftableStat = tryStatVfs(joinPosix(commonDir, "reftable"));
					return {
						repoRoot: cur,
						gitEntryPath,
						gitDir,
						commonDir,
						headPath: joinPosix(gitDir, "HEAD"),
						isReftable: Boolean(reftableStat?.isDirectory()),
					};
				}
			}
		}
		cur = parentPosix(cur);
	}
	return null;
}

function resolveRefShaFromVfs(info: VcsGitRepoInfo, refName: string): string | undefined {
	const loose = tryReadVfsText(joinPosix(info.commonDir, refName))?.trim();
	if (loose && /^[0-9a-f]{40,64}$/i.test(loose)) return loose;
	const packed = tryReadVfsText(joinPosix(info.commonDir, "packed-refs"));
	if (packed) {
		for (const line of packed.split(/\r?\n/)) {
			if (!line || line.startsWith("#") || line.startsWith("^")) continue;
			const parts = line.trim().split(/\s+/);
			if (parts.length >= 2 && parts[1] === refName && /^[0-9a-f]{40,64}$/i.test(parts[0]!)) {
				return parts[0];
			}
		}
	}
	return undefined;
}

function readHeadState(info: VcsGitRepoInfo, snapshot: OmpVcsSnapshot | null): VcsHeadState {
	const raw = tryReadVfsText(info.headPath)?.trim();
	if (raw) {
		if (raw.startsWith("ref:")) {
			const refName = raw.slice(4).trim();
			const branch = refName.startsWith("refs/heads/") ? refName.slice("refs/heads/".length) : undefined;
			const commit = resolveRefShaFromVfs(info, refName) ?? snapshot?.headShortSha ?? undefined;
			return {
				kind: "ref",
				refName,
				...(branch ? { branch } : {}),
				...(commit ? { commit } : {}),
			};
		}
		if (/^[0-9a-f]{7,64}$/i.test(raw)) {
			return { kind: "detached", commit: raw };
		}
	}
	if (snapshot) {
		if (snapshot.branch) {
			return {
				kind: "ref",
				refName: `refs/heads/${snapshot.branch}`,
				branch: snapshot.branch,
				...(snapshot.headShortSha ? { commit: snapshot.headShortSha } : {}),
			};
		}
		if (snapshot.headShortSha) {
			return { kind: "detached", commit: snapshot.headShortSha };
		}
	}
	return { kind: "unborn" };
}

function ensureExecSuccess(res: VcsGitResult, argv: string[]): string {
	if (res.exitCode !== 0) {
		const msg = res.stderr.trim() || `git ${argv[0] ?? ""} failed with exit code ${res.exitCode}`;
		throw vcsError("Cli", msg, res.exitCode, res.stdout, res.stderr);
	}
	return res.stdout;
}

function parsePorcelainStatusSummary(porcelain: string): VcsStatusSummary {
	let staged = 0;
	let unstaged = 0;
	let untracked = 0;
	for (const line of porcelain.split(/\r?\n/)) {
		if (line.length < 3) continue;
		if (line.startsWith("??")) {
			untracked++;
			continue;
		}
		if (line.startsWith("!!")) continue;
		if (line[0] !== " ") staged++;
		if (line[1] !== " ") unstaged++;
	}
	return { staged, unstaged, untracked };
}

function parseWorktreeListPorcelain(output: string): VcsWorktreeEntry[] {
	const entries: VcsWorktreeEntry[] = [];
	let current: Partial<VcsWorktreeEntry> | null = null;
	for (const rawLine of output.split(/\r?\n/)) {
		const line = rawLine.trim();
		if (!line) {
			if (current?.path) {
				entries.push({
					path: current.path,
					head: current.head,
					branch: current.branch,
					detached: Boolean(current.detached),
				});
			}
			current = null;
			continue;
		}
		if (line.startsWith("worktree ")) {
			current = { path: line.slice("worktree ".length).trim(), detached: false };
		} else if (current) {
			if (line.startsWith("HEAD ")) current.head = line.slice("HEAD ".length).trim();
			else if (line.startsWith("branch ")) {
				const ref = line.slice("branch ".length).trim();
				current.branch = ref.startsWith("refs/heads/") ? ref.slice("refs/heads/".length) : ref;
			} else if (line === "detached") {
				current.detached = true;
			}
		}
	}
	if (current?.path) {
		entries.push({
			path: current.path,
			head: current.head,
			branch: current.branch,
			detached: Boolean(current.detached),
		});
	}
	return entries;
}

export class BridgeVcsGitRepo {
	readonly #info: VcsGitRepoInfo;

	constructor(info: VcsGitRepoInfo) {
		this.#info = info;
	}

	async #exec(argv: string[], signal?: AbortSignal): Promise<VcsGitResult> {
		return activeBridge().vcsGitExec(this.#info.repoRoot, argv, signal);
	}

	async #execOk(argv: string[], signal?: AbortSignal): Promise<string> {
		const res = await this.#exec(argv, signal);
		return ensureExecSuccess(res, argv);
	}

	info(): VcsGitRepoInfo {
		return this.#info;
	}

	primaryRoot(): string {
		const snap = getVcsSnapshot(this.#info.repoRoot);
		if (snap) {
			const mainWt = snap.worktrees.find(w => w.isMain);
			return mainWt?.path ?? snap.repoRoot;
		}
		if (this.#info.commonDir !== this.#info.gitDir && this.#info.commonDir.endsWith("/.git")) {
			return this.#info.commonDir.slice(0, -5);
		}
		return this.#info.repoRoot;
	}

	linkedWorktree(): VcsLinkedWorktree | null {
		const primary = this.primaryRoot();
		if (normalizePosix(primary) !== normalizePosix(this.#info.repoRoot)) {
			return { root: this.#info.repoRoot, primaryRoot: primary };
		}
		return null;
	}

	headSync(): VcsHeadState {
		return readHeadState(this.#info, getVcsSnapshot(this.#info.repoRoot));
	}

	prefixOf(dir: string): string | null {
		const root = normalizePosix(this.#info.repoRoot);
		const target = normalizePosix(dir);
		if (target === root) return "";
		const prefix = root === "/" ? "/" : `${root}/`;
		if (!target.startsWith(prefix)) return null;
		return target.slice(prefix.length);
	}

	async head(signal?: AbortSignal | null): Promise<VcsHeadState> {
		const sync = this.headSync();
		if (sync.commit || !activeBridge()) return sync;
		const res = await this.#exec(["rev-parse", "HEAD"], signal ?? undefined).catch(() => null);
		if (res && res.exitCode === 0) {
			return { ...sync, commit: res.stdout.trim() };
		}
		return sync;
	}

	async headSha(signal?: AbortSignal | null): Promise<string | undefined> {
		const sync = this.headSync();
		if (sync.commit) return sync.commit;
		const res = await this.#exec(["rev-parse", "HEAD"], signal ?? undefined);
		return res.exitCode === 0 ? res.stdout.trim() : undefined;
	}

	async currentBranch(signal?: AbortSignal | null): Promise<string | undefined> {
		const sync = this.headSync();
		if (sync.branch) return sync.branch;
		const res = await this.#exec(["symbolic-ref", "--short", "HEAD"], signal ?? undefined);
		return res.exitCode === 0 ? res.stdout.trim() || undefined : undefined;
	}

	async defaultBranch(signal?: AbortSignal | null): Promise<string | undefined> {
		const originHead = tryReadVfsText(joinPosix(this.#info.commonDir, "refs/remotes/origin/HEAD"))?.trim();
		if (originHead?.startsWith("ref: refs/remotes/origin/")) {
			return originHead.slice("ref: refs/remotes/origin/".length) || undefined;
		}
		const execPromise = this.#exec(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], signal ?? undefined)
			.then(res => {
				if (res.exitCode !== 0) return undefined;
				const out = res.stdout.trim();
				return out.startsWith("origin/") ? out.slice("origin/".length) : out || undefined;
			})
			.catch(() => undefined);
		const timeoutPromise = new Promise<string | undefined>(resolve => {
			setTimeout(() => resolve("main"), 50);
		});
		return Promise.race([execPromise, timeoutPromise]);
	}

	async resolveRef(name: string, signal?: AbortSignal | null): Promise<string | undefined> {
		const res = await this.#exec(["rev-parse", "--verify", name], signal ?? undefined);
		return res.exitCode === 0 ? res.stdout.trim() : undefined;
	}

	async refExists(name: string, signal?: AbortSignal | null): Promise<boolean> {
		const res = await this.#exec(["rev-parse", "--verify", "--quiet", name], signal ?? undefined);
		return res.exitCode === 0;
	}

	async tagsAt(rev: string, signal?: AbortSignal | null): Promise<string[]> {
		const res = await this.#exec(["tag", "--points-at", rev], signal ?? undefined);
		if (res.exitCode !== 0) return [];
		return res.stdout.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
	}

	async listBranches(all: boolean, signal?: AbortSignal | null): Promise<string[]> {
		const args = ["branch", ...(all ? ["-a"] : []), "--format=%(refname:short)"];
		const res = await this.#exec(args, signal ?? undefined);
		if (res.exitCode !== 0) return [];
		return res.stdout.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
	}

	async isDirty(signal?: AbortSignal | null): Promise<boolean> {
		const snap = getVcsSnapshot(this.#info.repoRoot);
		if (snap) return snap.dirtyCount > 0 || snap.stagedCount > 0;
		const summary = await this.statusSummary(signal);
		return summary.staged > 0 || summary.unstaged > 0 || summary.untracked > 0;
	}

	async operationKind(_signal?: AbortSignal | null): Promise<"merge" | "cherry-pick" | "revert" | "rebase" | "am" | "unmerged-index" | null> {
		if (tryStatVfs(joinPosix(this.#info.gitDir, "MERGE_HEAD"))) return "merge";
		if (tryStatVfs(joinPosix(this.#info.gitDir, "CHERRY_PICK_HEAD"))) return "cherry-pick";
		if (tryStatVfs(joinPosix(this.#info.gitDir, "REVERT_HEAD"))) return "revert";
		if (
			tryStatVfs(joinPosix(this.#info.gitDir, "rebase-merge")) ||
			tryStatVfs(joinPosix(this.#info.gitDir, "rebase-apply"))
		) {
			return "rebase";
		}
		return null;
	}

	async statusPorcelain(options: { untracked?: string; pathspecs?: string[] } = {}, signal?: AbortSignal | null): Promise<string> {
		const args = ["status", "--porcelain"];
		if (options.untracked) args.push(`--untracked-files=${options.untracked}`);
		if (options.pathspecs?.length) args.push("--", ...options.pathspecs);
		return this.#execOk(args, signal ?? undefined);
	}

	async statusSummary(signal?: AbortSignal | null): Promise<VcsStatusSummary> {
		const snap = getVcsSnapshot(this.#info.repoRoot);
		if (snap) {
			return { staged: snap.stagedCount, unstaged: snap.dirtyCount, untracked: 0 };
		}
		const out = await this.statusPorcelain({}, signal);
		return parsePorcelainStatusSummary(out);
	}

	async configGet(key: string, signal?: AbortSignal | null): Promise<string | undefined> {
		const res = await this.#exec(["config", "--get", key], signal ?? undefined);
		return res.exitCode === 0 ? res.stdout.trim() : undefined;
	}

	async configSet(key: string, value: string, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["config", key, value], signal ?? undefined);
		return undefined;
	}

	async remoteList(signal?: AbortSignal | null): Promise<string[]> {
		const out = await this.#execOk(["remote"], signal ?? undefined);
		return out.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
	}

	async remoteUrl(name: string, signal?: AbortSignal | null): Promise<string | undefined> {
		const res = await this.#exec(["remote", "get-url", name], signal ?? undefined);
		return res.exitCode === 0 ? res.stdout.trim() : undefined;
	}

	async remoteAdd(name: string, url: string, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["remote", "add", name, url], signal ?? undefined);
		return undefined;
	}

	async worktrees(signal?: AbortSignal | null): Promise<VcsWorktreeEntry[]> {
		const snap = getVcsSnapshot(this.#info.repoRoot);
		if (snap && Array.isArray(snap.worktrees) && snap.worktrees.length > 0) {
			return snap.worktrees.map(wt => ({
				path: wt.path,
				head: wt.headSha ?? undefined,
				branch: wt.branch ?? undefined,
				detached: !wt.branch,
			}));
		}
		const out = await this.#execOk(["worktree", "list", "--porcelain"], signal ?? undefined);
		return parseWorktreeListPorcelain(out);
	}

	async worktreeAdd(
		wtPath: string,
		refName: string,
		options: { detach?: boolean } = {},
		signal?: AbortSignal | null,
	): Promise<VcsWorktreeAddResult> {
		const args = ["worktree", "add", ...(options.detach ? ["--detach"] : []), wtPath, refName];
		await this.#execOk(args, signal ?? undefined);
		return {};
	}

	async worktreeRemove(wtPath: string, force: boolean, signal?: AbortSignal | null): Promise<boolean> {
		const args = ["worktree", "remove", ...(force ? ["--force"] : []), wtPath];
		const res = await this.#exec(args, signal ?? undefined);
		return res.exitCode === 0;
	}

	async worktreePrune(signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["worktree", "prune"], signal ?? undefined);
		return undefined;
	}

	async logSubjects(count: number, signal?: AbortSignal | null): Promise<string[]> {
		const out = await this.#execOk(["log", `-n${count}`, "--format=%s"], signal ?? undefined);
		return out.split(/\r?\n/).filter(Boolean);
	}

	async logOnelines(count: number, signal?: AbortSignal | null): Promise<string[]> {
		const out = await this.#execOk(["log", `-n${count}`, "--oneline"], signal ?? undefined);
		return out.split(/\r?\n/).filter(Boolean);
	}

	async logCommits(
		options: { rev?: string; base?: string; path?: string; grep?: string; limit?: number } = {},
		signal?: AbortSignal | null,
	): Promise<VcsLogEntry[]> {
		const args = ["log", "--format=%H%x1f%h%x1f%an%x1f%aI%x1f%s"];
		if (options.limit) args.push(`-n${options.limit}`);
		if (options.grep) args.push(`--grep=${options.grep}`);
		if (options.base && options.rev) args.push(`${options.base}..${options.rev}`);
		else if (options.rev) args.push(options.rev);
		if (options.path) args.push("--", options.path);
		const out = await this.#execOk(args, signal ?? undefined);
		const entries: VcsLogEntry[] = [];
		for (const line of out.split(/\r?\n/)) {
			if (!line) continue;
			const [sha = "", shortSha = "", authorName = "", date = "", subject = ""] = line.split("\x1f");
			if (sha) entries.push({ sha, shortSha, authorName, date, subject });
		}
		return entries;
	}

	async revListRange(base: string, head: string, signal?: AbortSignal | null): Promise<string[]> {
		const out = await this.#execOk(["rev-list", `${base}..${head}`], signal ?? undefined);
		return out.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
	}

	async mergeBase(a: string, b: string, signal?: AbortSignal | null): Promise<string | undefined> {
		const res = await this.#exec(["merge-base", a, b], signal ?? undefined);
		return res.exitCode === 0 ? res.stdout.trim() : undefined;
	}

	async revListTouching(rev: string, file: string, limit: number, signal?: AbortSignal | null): Promise<string[]> {
		const out = await this.#execOk(["rev-list", `-n${limit}`, rev, "--", file], signal ?? undefined);
		return out.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
	}

	async commitDetails(rev: string, signal?: AbortSignal | null): Promise<VcsCommitDetails> {
		const out = await this.#execOk(
			["show", "--no-patch", "--format=%H%x1f%h%x1f%an%x1f%ae%x1f%aI%x1f%P%x1f%s%x1f%b", rev],
			signal ?? undefined,
		);
		const [sha = "", shortSha = "", authorName = "", authorEmail = "", date = "", parentsRaw = "", subject = "", body = ""] =
			out.split("\x1f");
		return {
			sha,
			shortSha,
			authorName,
			authorEmail,
			date,
			subject,
			body: body.trim(),
			parents: parentsRaw.split(/\s+/).filter(Boolean),
			files: [],
		};
	}

	async lsFiles(others: boolean, excludeStandard: boolean, signal?: AbortSignal | null): Promise<string[]> {
		const args = ["ls-files"];
		if (others) args.push("--others");
		if (excludeStandard) args.push("--exclude-standard");
		const out = await this.#execOk(args, signal ?? undefined);
		return out.split(/\r?\n/).filter(Boolean);
	}

	async lsTree(rev: string, paths: string[], signal?: AbortSignal | null): Promise<Array<{ path: string; mode: string }>> {
		const args = ["ls-tree", "-r", rev, ...(paths.length ? ["--", ...paths] : [])];
		const out = await this.#execOk(args, signal ?? undefined);
		const rows: Array<{ path: string; mode: string }> = [];
		for (const line of out.split(/\r?\n/)) {
			if (!line) continue;
			const tab = line.indexOf("\t");
			if (tab < 0) continue;
			const mode = line.slice(0, tab).split(/\s+/)[0] ?? "100644";
			rows.push({ path: line.slice(tab + 1), mode });
		}
		return rows;
	}

	async submodulePaths(_signal?: AbortSignal | null): Promise<string[]> {
		return [];
	}

	async showBlob(spec: string, maxBytes?: number | null, signal?: AbortSignal | null): Promise<VcsShowResult> {
		const out = await this.#execOk(["show", spec], signal ?? undefined);
		const buf = Buffer.from(out, "utf8");
		if (typeof maxBytes === "number" && buf.byteLength > maxBytes) {
			return { data: buf.subarray(0, maxBytes) as unknown as globalThis.Buffer, truncated: true };
		}
		return { data: buf as unknown as globalThis.Buffer, truncated: false };
	}

	async treeEntryInfo(rev: string, filePath: string, signal?: AbortSignal | null): Promise<{ kind: string; size: number } | undefined> {
		const res = await this.#exec(["cat-file", "-t", `${rev}:${filePath}`], signal ?? undefined);
		if (res.exitCode !== 0) return undefined;
		const kind = res.stdout.trim() || "blob";
		const sizeRes = await this.#exec(["cat-file", "-s", `${rev}:${filePath}`], signal ?? undefined);
		const size = sizeRes.exitCode === 0 ? Number.parseInt(sizeRes.stdout.trim(), 10) || 0 : 0;
		return { kind, size };
	}

	async readTreeDir(rev: string, dirPath: string, signal?: AbortSignal | null): Promise<Array<{ name: string; kind: string }>> {
		const target = dirPath ? `${rev}:${dirPath}` : rev;
		const out = await this.#execOk(["ls-tree", target], signal ?? undefined);
		return out
			.split(/\r?\n/)
			.filter(Boolean)
			.map(line => {
				const tab = line.indexOf("\t");
				const meta = tab >= 0 ? line.slice(0, tab).split(/\s+/) : [];
				const name = tab >= 0 ? line.slice(tab + 1) : line;
				return { name, kind: meta[1] ?? "blob" };
			});
	}

	async readTreeBlob(rev: string, filePath: string, maxBytes?: number | null, signal?: AbortSignal | null): Promise<VcsShowResult> {
		return this.showBlob(`${rev}:${filePath}`, maxBytes, signal);
	}

	async writeBlob(_data: Uint8Array, _signal?: AbortSignal | null): Promise<string> {
		throw vcsError("Unsupported", "writeBlob is not supported over remote gitExec bridge");
	}

	async worktreeToGit(entries: Array<{ data: Uint8Array }>, _signal?: AbortSignal | null): Promise<globalThis.Buffer[]> {
		return entries.map(e => Buffer.from(e.data) as unknown as globalThis.Buffer);
	}

	async showCommit(rev: string, maxBytes?: number | null, signal?: AbortSignal | null): Promise<VcsShowResult> {
		return this.showBlob(rev, maxBytes, signal);
	}

	async lfsMediaDir(_signal?: AbortSignal | null): Promise<string | undefined> {
		return undefined;
	}

	async diffText(options: { staged?: boolean; base?: string; head?: string; pathspecs?: string[] } = {}, signal?: AbortSignal | null): Promise<string> {
		const args = ["diff"];
		if (options.staged) args.push("--cached");
		if (options.base && options.head) args.push(options.base, options.head);
		else if (options.base) args.push(options.base);
		if (options.pathspecs?.length) args.push("--", ...options.pathspecs);
		return this.#execOk(args, signal ?? undefined);
	}

	async diffNoIndex(left: string, right: string, binary: boolean, signal?: AbortSignal | null): Promise<string> {
		const args = ["diff", "--no-index", ...(binary ? ["--binary"] : []), "--", left, right];
		const res = await this.#exec(args, signal ?? undefined);
		if (res.exitCode !== 0 && res.exitCode !== 1) throw vcsError("Cli", res.stderr || "git diff failed", res.exitCode);
		return res.stdout;
	}

	async diffBlobs(_change: unknown, _binary: boolean, _signal?: AbortSignal | null): Promise<string> {
		return "";
	}

	async changedFiles(options: { staged?: boolean; base?: string; head?: string } = {}, signal?: AbortSignal | null): Promise<string[]> {
		const args = ["diff", "--name-only"];
		if (options.staged) args.push("--cached");
		if (options.base && options.head) args.push(options.base, options.head);
		else if (options.base) args.push(options.base);
		const out = await this.#execOk(args, signal ?? undefined);
		return out.split(/\r?\n/).filter(Boolean);
	}

	async numstat(options: { staged?: boolean; base?: string; head?: string } = {}, signal?: AbortSignal | null): Promise<VcsNumstatEntry[]> {
		const args = ["diff", "--numstat"];
		if (options.staged) args.push("--cached");
		if (options.base && options.head) args.push(options.base, options.head);
		else if (options.base) args.push(options.base);
		const out = await this.#execOk(args, signal ?? undefined);
		const rows: VcsNumstatEntry[] = [];
		for (const line of out.split(/\r?\n/)) {
			if (!line) continue;
			const [a, r, file] = line.split("\t");
			if (!file) continue;
			const binary = a === "-" || r === "-";
			rows.push({
				path: file,
				added: binary ? undefined : Number.parseInt(a ?? "0", 10),
				removed: binary ? undefined : Number.parseInt(r ?? "0", 10),
				skipped: false,
			});
		}
		return rows;
	}

	async hasDiff(options: { staged?: boolean; base?: string; head?: string } = {}, signal?: AbortSignal | null): Promise<boolean> {
		const files = await this.changedFiles(options, signal);
		return files.length > 0;
	}

	async diffTree(base: string, head: string, binary: boolean, signal?: AbortSignal | null): Promise<string> {
		const args = ["diff-tree", "-p", ...(binary ? ["--binary"] : []), base, head];
		return this.#execOk(args, signal ?? undefined);
	}

	async stageFiles(files: string[], signal?: AbortSignal | null): Promise<undefined> {
		if (files.length > 0) await this.#execOk(["add", "--", ...files], signal ?? undefined);
		return undefined;
	}

	async unstage(files: string[], signal?: AbortSignal | null): Promise<undefined> {
		if (files.length > 0) await this.#execOk(["reset", "HEAD", "--", ...files], signal ?? undefined);
		return undefined;
	}

	async stageHunks(_selections: unknown[], _rawDiff?: string | null, _signal?: AbortSignal | null): Promise<undefined> {
		throw vcsError("Unsupported", "stageHunks is unsupported over remote gitExec bridge");
	}

	async commitCreate(message: string, options: { amend?: boolean; noVerify?: boolean } = {}, signal?: AbortSignal | null): Promise<string> {
		const args = ["commit", "-m", message];
		if (options.amend) args.push("--amend");
		if (options.noVerify) args.push("--no-verify");
		await this.#execOk(args, signal ?? undefined);
		return (await this.headSha(signal)) ?? "";
	}

	async commitReconciled(message: string, options: { amend?: boolean; noVerify?: boolean } = {}, _selection: string, signal?: AbortSignal | null): Promise<{ sha: string; indexNotes: string[] }> {
		const sha = await this.commitCreate(message, options, signal);
		return { sha, indexNotes: [] };
	}

	async commitTree(tree: string, parents: string[], message: string, _author?: unknown, signal?: AbortSignal | null): Promise<string> {
		const args = ["commit-tree", tree, ...parents.flatMap(p => ["-p", p]), "-m", message];
		return (await this.#execOk(args, signal ?? undefined)).trim();
	}

	async checkout(rev: string, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["checkout", rev], signal ?? undefined);
		return undefined;
	}

	async createBranch(name: string, start: string, force: boolean, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["branch", ...(force ? ["-f"] : []), name, start], signal ?? undefined);
		return undefined;
	}

	async deleteBranch(name: string, force: boolean, signal?: AbortSignal | null): Promise<boolean> {
		const res = await this.#exec(["branch", force ? "-D" : "-d", name], signal ?? undefined);
		return res.exitCode === 0;
	}

	async checkoutNewBranch(name: string, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["checkout", "-b", name], signal ?? undefined);
		return undefined;
	}

	async restore(options: { source?: string; staged?: boolean; worktree?: boolean; files?: string[] } = {}, signal?: AbortSignal | null): Promise<undefined> {
		const args = ["restore"];
		if (options.source) args.push(`--source=${options.source}`);
		if (options.staged) args.push("--staged");
		if (options.worktree) args.push("--worktree");
		if (options.files?.length) args.push("--", ...options.files);
		await this.#execOk(args, signal ?? undefined);
		return undefined;
	}

	async reset(mode: string, target?: string | null, signal?: AbortSignal | null): Promise<undefined> {
		const args = ["reset", `--${mode}`, ...(target ? [target] : [])];
		await this.#execOk(args, signal ?? undefined);
		return undefined;
	}

	async clean(options: { force?: boolean; directories?: boolean } = {}, signal?: AbortSignal | null): Promise<undefined> {
		const args = ["clean", ...(options.force ? ["-f"] : []), ...(options.directories ? ["-d"] : [])];
		await this.#execOk(args, signal ?? undefined);
		return undefined;
	}

	async readTree(treeish: string, _indexPath?: string | null, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["read-tree", treeish], signal ?? undefined);
		return undefined;
	}

	async readTreeKeepingSparse(treeish: string, _indexPath: string, signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["read-tree", treeish], signal ?? undefined);
		return undefined;
	}

	async writeTree(_indexPath?: string | null, signal?: AbortSignal | null): Promise<string> {
		return (await this.#execOk(["write-tree"], signal ?? undefined)).trim();
	}

	async applyPatch(_patch: string, _options: unknown, _signal?: AbortSignal | null): Promise<undefined> {
		throw vcsError("Unsupported", "applyPatch requires stdin piping not supported in bridge gitExec");
	}

	async canApplyPatch(_patch: string, _options: unknown, _signal?: AbortSignal | null): Promise<boolean> {
		return false;
	}

	async cherryPick(rev: string, signal?: AbortSignal | null): Promise<undefined> {
		const res = await this.#exec(["cherry-pick", rev], signal ?? undefined);
		if (res.exitCode !== 0) {
			const combined = `${res.stdout}\n${res.stderr}`;
			if (/previous cherry-pick is now empty/i.test(combined)) {
				throw vcsError("EmptyCherryPick", combined.trim(), res.exitCode, res.stdout, res.stderr);
			}
			throw vcsError("Cli", combined.trim() || "git cherry-pick failed", res.exitCode, res.stdout, res.stderr);
		}
		return undefined;
	}

	async cherryPickAbort(signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["cherry-pick", "--abort"], signal ?? undefined);
		return undefined;
	}

	async cherryPickSkip(signal?: AbortSignal | null): Promise<undefined> {
		await this.#execOk(["cherry-pick", "--skip"], signal ?? undefined);
		return undefined;
	}

	async stashPush(message?: string | null, signal?: AbortSignal | null): Promise<boolean> {
		const args = ["stash", "push", ...(message ? ["-m", message] : [])];
		const out = await this.#execOk(args, signal ?? undefined);
		return !/No local changes to save/i.test(out);
	}

	async stashTryPop(reinstateIndex: boolean, signal?: AbortSignal | null): Promise<boolean> {
		const args = ["stash", "pop", ...(reinstateIndex ? ["--index"] : [])];
		const res = await this.#exec(args, signal ?? undefined);
		return res.exitCode === 0;
	}

	async push(options: { remote?: string; refspec?: string; forceWithLease?: boolean } = {}, signal?: AbortSignal | null): Promise<void> {
		const args = ["push", ...(options.forceWithLease ? ["--force-with-lease"] : [])];
		if (options.remote) args.push(options.remote);
		if (options.refspec) args.push(options.refspec);
		await this.#execOk(args, signal ?? undefined);
	}

	async fetch(remote: string, source: string, target: string, _timeoutMs?: number | null, signal?: AbortSignal | null): Promise<void> {
		const refspec = target ? `${source}:${target}` : source;
		await this.#execOk(["fetch", remote, ...(refspec ? [refspec] : [])], signal ?? undefined);
	}
}

export class BridgeVcsRepo {
	readonly #git: BridgeVcsGitRepo;

	constructor(gitRepo: BridgeVcsGitRepo) {
		this.#git = gitRepo;
	}

	kind(): string { return "git"; }
	root(): string { return this.#git.info().repoRoot; }
	primaryRoot(): string { return this.#git.primaryRoot(); }
	prefixOf(dir: string): string | null { return this.#git.prefixOf(dir); }
	watchTarget(): string { return this.#git.info().headPath; }
	supports(feature: string): boolean { return feature === "stagedDiff" || feature === "revDiff"; }
	asGit(): BridgeVcsGitRepo { return this.#git; }
	asJj(): null { return null; }
	label(signal?: AbortSignal | null): Promise<string | undefined> { return this.#git.currentBranch(signal); }
	headId(signal?: AbortSignal | null): Promise<string | undefined> { return this.#git.headSha(signal); }
	statusSummary(signal?: AbortSignal | null): Promise<VcsStatusSummary> { return this.#git.statusSummary(signal); }
	statusPorcelain(options: { untracked?: string; pathspecs?: string[] } = {}, signal?: AbortSignal | null): Promise<string> {
		return this.#git.statusPorcelain(options, signal);
	}
	diffText(options: { staged?: boolean; base?: string; head?: string; pathspecs?: string[] } = {}, signal?: AbortSignal | null): Promise<string> {
		return this.#git.diffText(options, signal);
	}
	changedFiles(options: { staged?: boolean; base?: string; head?: string } = {}, signal?: AbortSignal | null): Promise<string[]> {
		return this.#git.changedFiles(options, signal);
	}
	numstat(options: { staged?: boolean; base?: string; head?: string } = {}, signal?: AbortSignal | null): Promise<VcsNumstatEntry[]> {
		return this.#git.numstat(options, signal);
	}
	uncommittedDiff(files: string[], signal?: AbortSignal | null): Promise<string> {
		return this.#git.diffText({ pathspecs: files }, signal);
	}
}

export function gitInfo(dir: string): VcsGitRepoInfo | null {
	const vfsInfo = discoverVfsGitInfo(dir);
	if (vfsInfo) return vfsInfo;

	const snap = getVcsSnapshot(dir);
	if (!snap) return null;

	const norm = normalizePosix(dir);
	const matchedWt = snap.worktrees?.find(wt => isWithinRoot(wt.path, norm));
	const repoRoot = matchedWt?.path ?? snap.repoRoot;
	const gitDir = joinPosix(repoRoot, ".git");
	const commonDir = joinPosix(snap.repoRoot, ".git");
	return {
		repoRoot,
		gitEntryPath: gitDir,
		gitDir,
		commonDir,
		headPath: joinPosix(gitDir, "HEAD"),
		isReftable: false,
	};
}

export function git(dir: string, _options?: VcsGitDiscoverOptions): BridgeVcsGitRepo | null {
	const info = gitInfo(dir);
	return info ? new BridgeVcsGitRepo(info) : null;
}

export function repo(dir: string): BridgeVcsRepo | null {
	const gitRepo = git(dir);
	return gitRepo ? new BridgeVcsRepo(gitRepo) : null;
}

export function repoForDisplay(dir: string): BridgeVcsRepo | null {
	return repo(dir);
}

export function require(dir: string, ...features: string[]): BridgeVcsRepo {
	const discovered = repo(dir);
	if (!discovered) throw vcsError("NotARepository", `not a repository: ${dir}`);
	for (const feature of features) {
		if (!discovered.supports(feature)) {
			throw vcsError("Unsupported", `\`${feature}\` is not supported on a ${discovered.kind()} repository`);
		}
	}
	return discovered;
}

export function requireGit(dir: string, options?: VcsGitDiscoverOptions): BridgeVcsGitRepo {
	const found = git(dir, options);
	if (!found) throw vcsError("NotARepository", `not a repository: ${dir}`);
	return found;
}

export function jj(_dir: string): null {
	return null;
}

export function isPureJj(_dir: string): boolean {
	return false;
}

export async function clone(
	url: string,
	target: string,
	_options: unknown = {},
	signal?: AbortSignal,
): Promise<void> {
	const res = await activeBridge().vcsGitExec(target, ["clone", url, target], signal);
	ensureExecSuccess(res, ["clone", url, target]);
}

export async function detachGitDir(
	_worktreeRoot: string,
	_sourceCommonDir: string,
	_signal?: AbortSignal,
): Promise<"no-git" | "independent" | "detached"> {
	return "no-git";
}

export async function copyGitObjects(_isolationRoot: string, _sourceRoot: string): Promise<void> {
	throw vcsError("Unsupported", "copyGitObjects is unavailable on iPadOS");
}

/** Hard no-op on iPadOS (App Store sandbox): never executes arbitrary repository hook scripts. */
export async function runPostCheckoutHook(
	_worktreeRoot: string,
	_head: string,
): Promise<{ exitCode: number; stdout: Uint8Array; stderr: Uint8Array }> {
	return {
		exitCode: 1,
		stdout: new Uint8Array(0),
		stderr: textEncoder.encode("post-checkout hooks are disabled on iPadOS (App Store sandbox)"),
	};
}

export function joinPatches(parts: string[]): string {
	return parts
		.filter(part => part.length > 0)
		.map(part => (part.endsWith("\n") ? part : `${part}\n`))
		.join("");
}

export function validateHunkSelections(_rawDiff: string, _selections: unknown[]): Array<{ path: string; message: string }> {
	return [];
}
