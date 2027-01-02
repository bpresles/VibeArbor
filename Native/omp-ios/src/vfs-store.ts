import { Buffer } from "../shims/node-buffer";

export type VfsNodeKind = "file" | "dir" | "symlink";

export interface VfsFileMeta {
	kind: "file";
	size: number;
	mtimeMs: number;
	mode: number;
	ino: number;
}

export interface VfsDirMeta {
	kind: "dir";
	mtimeMs: number;
	mode: number;
	ino: number;
}

export interface VfsSymlinkMeta {
	kind: "symlink";
	target: string;
	mtimeMs: number;
	mode: number;
	ino: number;
}

export type VfsHydrateFileInput =
	| string
	| Uint8Array
	| {
			kind?: VfsNodeKind;
			isDirectory?: boolean;
			isSymbolicLink?: boolean;
			content?: string | Uint8Array;
			data?: string | Uint8Array;
			contentBase64?: string;
			base64?: string;
			encoding?: "utf8" | "base64";
			target?: string;
			size?: number;
			mtimeMs?: number;
			mode?: number;
	  };

export interface VfsHydrateEntry {
	path: string;
	kind?: VfsNodeKind;
	isDirectory?: boolean;
	isSymbolicLink?: boolean;
	content?: string | Uint8Array;
	contentBase64?: string;
	base64?: string;
	target?: string;
	size?: number;
	mtimeMs?: number;
	mode?: number;
}

export type VfsHydratePayload =
	| {
			ompConfigRoot?: string;
			worktreeRoot?: string;
			bridgeToken?: string;
			bridgeBaseUrl?: string;
			root?: string;
			dirs?: string[];
			files?: Record<string, VfsHydrateFileInput>;
			symlinks?: Record<string, string>;
			entries?: VfsHydrateEntry[];
	  }
	| VfsHydrateEntry[]
	| Record<string, VfsHydrateFileInput>;

export type VfsExternalChangeEntry =
	| null
	| {
			kind?: VfsNodeKind | "deleted";
			isDirectory?: boolean;
			isSymbolicLink?: boolean;
			deleted?: boolean;
			content?: string | Uint8Array;
			contentBase64?: string;
			base64?: string;
			target?: string;
			size?: number;
			mtimeMs?: number;
			mode?: number;
	  };

export type VfsRpcMessage =
	| { type: "vfs.write"; requestId?: string; path: string; contentBase64: string; byteLength: number; mtimeMs: number }
	| { type: "vfs.append"; requestId?: string; path: string; contentBase64: string; byteLength: number; mtimeMs: number }
	| { type: "vfs.mkdir"; requestId?: string; path: string; recursive: boolean; mode: number }
	| { type: "vfs.rename"; requestId?: string; oldPath: string; newPath: string }
	| { type: "vfs.rm"; requestId?: string; path: string; recursive: boolean; force: boolean }
	| { type: "vfs.asyncOp"; requestId?: string; op: string; [key: string]: unknown };

export type VfsTransport = (message: VfsRpcMessage) => void | Promise<void>;

export type VfsSyncFallbackOp = "stat" | "readdir" | "read" | "realpath";

export interface VfsSyncFallbackDirent {
	name: string;
	kind?: VfsNodeKind;
	isFile?: boolean;
	isDirectory?: boolean;
	isSymbolicLink?: boolean;
}

export interface VfsSyncFallbackResult {
	found: boolean;
	kind?: VfsNodeKind;
	isFile?: boolean;
	isDirectory?: boolean;
	isSymbolicLink?: boolean;
	contentBase64?: string;
	content?: string | Uint8Array;
	entries?: Array<VfsSyncFallbackDirent | string>;
	withFileTypes?: VfsSyncFallbackDirent[];
	target?: string;
	path?: string;
	realpath?: string;
	size?: number;
	mtimeMs?: number;
	mode?: number;
}

export type VfsSyncFallback = (op: VfsSyncFallbackOp, normalizedPath: string) => VfsSyncFallbackResult | null;

export interface VfsErrorEvent {
	requestId: string;
	op: string;
	path?: string;
	code: string;
	message: string;
	denied?: boolean;
	sensitive?: boolean;
	payload: Record<string, unknown>;
}

export type VfsErrorHandler = (error: VfsErrorEvent) => void;

interface PendingVfsRequest {
	msg: VfsRpcMessage;
	resolve?: (result: Record<string, unknown>) => void;
	reject?: (err: Error) => void;
}

interface InternalFileNode {
	kind: "file";
	ino: number;
	mode: number;
	data: Uint8Array;
	contentLoaded: boolean;
	reportedSize?: number;
	atimeMs: number;
	mtimeMs: number;
	ctimeMs: number;
	birthtimeMs: number;
}

interface InternalDirNode {
	kind: "dir";
	ino: number;
	mode: number;
	dirLoaded: boolean;
	atimeMs: number;
	mtimeMs: number;
	ctimeMs: number;
	birthtimeMs: number;
}

interface InternalSymlinkNode {
	kind: "symlink";
	ino: number;
	mode: number;
	target: string;
	atimeMs: number;
	mtimeMs: number;
	ctimeMs: number;
	birthtimeMs: number;
}

type InternalNode = InternalFileNode | InternalDirNode | InternalSymlinkNode;

interface OpenFd {
	fd: number;
	path: string;
	node: InternalFileNode;
	flags: number;
	position: number;
	appendOnly: boolean;
	readable: boolean;
	writable: boolean;
}

export const VFS_FS_CONSTANTS = {
	F_OK: 0,
	R_OK: 4,
	W_OK: 2,
	X_OK: 1,
	O_RDONLY: 0,
	O_WRONLY: 1,
	O_RDWR: 2,
	O_CREAT: 64,
	O_EXCL: 128,
	O_TRUNC: 512,
	O_APPEND: 1024,
	COPYFILE_EXCL: 1,
	COPYFILE_FICLONE: 2,
	COPYFILE_FICLONE_FORCE: 4,
	S_IFMT: 0o170000,
	S_IFREG: 0o100000,
	S_IFDIR: 0o040000,
	S_IFLNK: 0o120000,
} as const;

const DEFAULT_BRIDGE_BASE_URL = "vibearbor-omp://local/_va_bridge/vfs";
const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

function makeFsError(code: string, syscall: string, targetPath: string, message?: string): Error & { code: string; syscall: string; path: string; errno: number } {
	const errnoMap: Record<string, number> = {
		EPERM: -1,
		ENOENT: -2,
		EIO: -5,
		EBADF: -9,
		EACCES: -13,
		EBUSY: -16,
		EEXIST: -17,
		ENOTDIR: -20,
		EISDIR: -21,
		EINVAL: -22,
		EFBIG: -27,
		ENOSYS: -38,
		ENOTEMPTY: -39,
		ELOOP: -40,
	};
	const defaultMsg =
		code === "ENOENT"
			? `ENOENT: no such file or directory, ${syscall} '${targetPath}'`
			: code === "EEXIST"
				? `EEXIST: file already exists, ${syscall} '${targetPath}'`
				: code === "EISDIR"
					? `EISDIR: illegal operation on a directory, ${syscall} '${targetPath}'`
					: code === "ENOTDIR"
						? `ENOTDIR: not a directory, ${syscall} '${targetPath}'`
						: code === "EBADF"
							? `EBADF: bad file descriptor, ${syscall}`
							: code === "ENOTEMPTY"
								? `ENOTEMPTY: directory not empty, ${syscall} '${targetPath}'`
								: `${code}: ${syscall} '${targetPath}'`;
	const err = new Error(message ?? defaultMsg) as Error & { code: string; syscall: string; path: string; errno: number };
	err.code = code;
	err.syscall = syscall;
	err.path = targetPath;
	err.errno = errnoMap[code] ?? -1;
	return err;
}

function normalizeRawPosix(input: unknown, baseDir = "/workspace"): string {
	let raw = typeof input === "string" ? input : input instanceof URL ? input.pathname : String(input ?? "");
	if (raw.startsWith("file://")) {
		try {
			raw = new URL(raw).pathname;
		} catch {
			raw = raw.slice(7);
		}
	}
	if (!raw) return baseDir || "/workspace";
	const abs = raw.startsWith("/");
	const joined = abs ? raw : `${baseDir || "/workspace"}/${raw}`;
	const out: string[] = [];
	for (const seg of joined.split("/")) {
		if (!seg || seg === ".") continue;
		if (seg === "..") {
			if (out.length > 0) out.pop();
		} else {
			out.push(seg);
		}
	}
	return `/${out.join("/")}`;
}

function resolveResultKind(
	obj: { kind?: unknown; isFile?: unknown; isDirectory?: unknown; isSymbolicLink?: unknown },
	fallbackOp?: VfsSyncFallbackOp,
): VfsNodeKind | undefined {
	if (obj.kind === "file" || obj.kind === "dir" || obj.kind === "symlink") return obj.kind;
	if (obj.isSymbolicLink === true) return "symlink";
	if (obj.isDirectory === true) return "dir";
	if (obj.isFile === true) return "file";
	if (fallbackOp === "readdir") return "dir";
	if (fallbackOp === "read") return "file";
	return undefined;
}

function parentDirOf(normPath: string): string {
	if (normPath === "/") return "/";
	const idx = normPath.lastIndexOf("/");
	return idx <= 0 ? "/" : normPath.slice(0, idx);
}

function baseNameOf(normPath: string): string {
	if (normPath === "/") return "";
	const idx = normPath.lastIndexOf("/");
	return normPath.slice(idx + 1);
}

function bytesToBase64(bytes: Uint8Array): string {
	let bin = "";
	const chunkSize = 0x8000;
	for (let i = 0; i < bytes.length; i += chunkSize) {
		const sub = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
		bin += String.fromCharCode(...sub);
	}
	return btoa(bin);
}

function base64ToBytes(b64: string): Uint8Array {
	const clean = b64.replace(/-/g, "+").replace(/_/g, "/");
	const bin = atob(clean);
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

function toBase64Url(text: string): string {
	return bytesToBase64(textEncoder.encode(text)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function toUint8Array(data: string | ArrayBufferView | ArrayBuffer, encoding: string = "utf8"): Uint8Array {
	if (typeof data === "string") {
		const enc = encoding.toLowerCase();
		if (enc === "base64" || enc === "base64url") return base64ToBytes(data);
		if (enc === "hex") {
			const clean = data.length % 2 === 0 ? data : `0${data}`;
			const out = new Uint8Array(clean.length / 2);
			for (let i = 0; i < out.length; i++) out[i] = Number.parseInt(clean.slice(i * 2, i * 2 + 2), 16);
			return out;
		}
		return textEncoder.encode(data);
	}
	if (data instanceof ArrayBuffer) return new Uint8Array(data).slice();
	return new Uint8Array(data.buffer, data.byteOffset, data.byteLength).slice();
}

function parseOpenFlags(flags: string | number | undefined): number {
	if (typeof flags === "number") return flags;
	const f = flags ?? "r";
	switch (f) {
		case "r":
			return VFS_FS_CONSTANTS.O_RDONLY;
		case "r+":
			return VFS_FS_CONSTANTS.O_RDWR;
		case "rs+":
		case "sr+":
			return VFS_FS_CONSTANTS.O_RDWR;
		case "w":
			return VFS_FS_CONSTANTS.O_WRONLY | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_TRUNC;
		case "wx":
		case "xw":
			return VFS_FS_CONSTANTS.O_WRONLY | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_TRUNC | VFS_FS_CONSTANTS.O_EXCL;
		case "w+":
			return VFS_FS_CONSTANTS.O_RDWR | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_TRUNC;
		case "wx+":
		case "xw+":
			return VFS_FS_CONSTANTS.O_RDWR | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_TRUNC | VFS_FS_CONSTANTS.O_EXCL;
		case "a":
			return VFS_FS_CONSTANTS.O_WRONLY | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_APPEND;
		case "ax":
		case "xa":
			return VFS_FS_CONSTANTS.O_WRONLY | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_APPEND | VFS_FS_CONSTANTS.O_EXCL;
		case "a+":
			return VFS_FS_CONSTANTS.O_RDWR | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_APPEND;
		case "ax+":
		case "xa+":
			return VFS_FS_CONSTANTS.O_RDWR | VFS_FS_CONSTANTS.O_CREAT | VFS_FS_CONSTANTS.O_APPEND | VFS_FS_CONSTANTS.O_EXCL;
		default:
			return VFS_FS_CONSTANTS.O_RDONLY;
	}
}

export class VfsStats {
	dev: number;
	ino: number;
	mode: number;
	nlink: number;
	uid: number;
	gid: number;
	rdev: number;
	size: number;
	blksize: number;
	blocks: number;
	atimeMs: number;
	mtimeMs: number;
	ctimeMs: number;
	birthtimeMs: number;
	atime: Date;
	mtime: Date;
	ctime: Date;
	birthtime: Date;
	#kind: VfsNodeKind;

	constructor(node: InternalNode) {
		this.#kind = node.kind;
		this.dev = 1;
		this.ino = node.ino;
		const typeBits =
			node.kind === "dir"
				? VFS_FS_CONSTANTS.S_IFDIR
				: node.kind === "symlink"
					? VFS_FS_CONSTANTS.S_IFLNK
					: VFS_FS_CONSTANTS.S_IFREG;
		this.mode = typeBits | (node.mode & 0o7777);
		this.nlink = 1;
		this.uid = 501;
		this.gid = 20;
		this.rdev = 0;
		this.size =
			node.kind === "file"
				? (node.contentLoaded ? node.data.byteLength : (node.reportedSize ?? node.data.byteLength))
				: node.kind === "symlink"
					? node.target.length
					: 0;
		this.blksize = 4096;
		this.blocks = Math.ceil(this.size / 512);
		this.atimeMs = node.atimeMs;
		this.mtimeMs = node.mtimeMs;
		this.ctimeMs = node.ctimeMs;
		this.birthtimeMs = node.birthtimeMs;
		this.atime = new Date(node.atimeMs);
		this.mtime = new Date(node.mtimeMs);
		this.ctime = new Date(node.ctimeMs);
		this.birthtime = new Date(node.birthtimeMs);
	}

	isFile(): boolean { return this.#kind === "file"; }
	isDirectory(): boolean { return this.#kind === "dir"; }
	isSymbolicLink(): boolean { return this.#kind === "symlink"; }
	isBlockDevice(): boolean { return false; }
	isCharacterDevice(): boolean { return false; }
	isFIFO(): boolean { return false; }
	isSocket(): boolean { return false; }
}

export class VfsBigIntStats {
	dev: bigint;
	ino: bigint;
	mode: bigint;
	nlink: bigint;
	uid: bigint;
	gid: bigint;
	rdev: bigint;
	size: bigint;
	blksize: bigint;
	blocks: bigint;
	atimeMs: bigint;
	mtimeMs: bigint;
	ctimeMs: bigint;
	birthtimeMs: bigint;
	atimeNs: bigint;
	mtimeNs: bigint;
	ctimeNs: bigint;
	birthtimeNs: bigint;
	atime: Date;
	mtime: Date;
	ctime: Date;
	birthtime: Date;
	#kind: VfsNodeKind;

	constructor(node: InternalNode) {
		const s = new VfsStats(node);
		this.#kind = node.kind;
		this.dev = BigInt(s.dev);
		this.ino = BigInt(s.ino);
		this.mode = BigInt(s.mode);
		this.nlink = BigInt(s.nlink);
		this.uid = BigInt(s.uid);
		this.gid = BigInt(s.gid);
		this.rdev = BigInt(s.rdev);
		this.size = BigInt(s.size);
		this.blksize = BigInt(s.blksize);
		this.blocks = BigInt(s.blocks);
		this.atimeMs = BigInt(Math.trunc(s.atimeMs));
		this.mtimeMs = BigInt(Math.trunc(s.mtimeMs));
		this.ctimeMs = BigInt(Math.trunc(s.ctimeMs));
		this.birthtimeMs = BigInt(Math.trunc(s.birthtimeMs));
		this.atimeNs = this.atimeMs * 1_000_000n;
		this.mtimeNs = this.mtimeMs * 1_000_000n;
		this.ctimeNs = this.ctimeMs * 1_000_000n;
		this.birthtimeNs = this.birthtimeMs * 1_000_000n;
		this.atime = s.atime;
		this.mtime = s.mtime;
		this.ctime = s.ctime;
		this.birthtime = s.birthtime;
	}

	isFile(): boolean { return this.#kind === "file"; }
	isDirectory(): boolean { return this.#kind === "dir"; }
	isSymbolicLink(): boolean { return this.#kind === "symlink"; }
	isBlockDevice(): boolean { return false; }
	isCharacterDevice(): boolean { return false; }
	isFIFO(): boolean { return false; }
	isSocket(): boolean { return false; }
}

export class VfsDirent {
	name: string;
	parentPath: string;
	path: string;
	#kind: VfsNodeKind;

	constructor(name: string, parentPath: string, kind: VfsNodeKind) {
		this.name = name;
		this.parentPath = parentPath;
		this.path = parentPath;
		this.#kind = kind;
	}

	isFile(): boolean { return this.#kind === "file"; }
	isDirectory(): boolean { return this.#kind === "dir"; }
	isSymbolicLink(): boolean { return this.#kind === "symlink"; }
	isBlockDevice(): boolean { return false; }
	isCharacterDevice(): boolean { return false; }
	isFIFO(): boolean { return false; }
	isSocket(): boolean { return false; }
}

class VfsStore {
	#nodes = new Map<string, InternalNode>();
	#tombstones = new Set<string>();
	#negativeCache = new Set<string>();
	#fds = new Map<number, OpenFd>();
	#nextIno = 1;
	#nextFd = 3;
	#nextReqId = 1;
	#transport: VfsTransport | null = null;
	#syncFallback: VfsSyncFallback | null = null;
	#errorHandler: VfsErrorHandler | null = null;
	#bridgeToken = "";
	#bridgeBaseUrl = DEFAULT_BRIDGE_BASE_URL;
	#worktreeRoot = "/workspace";
	#ompConfigRoot = "/workspace/.omp";
	#pendingWrites: VfsRpcMessage[] = [];
	#pendingRequests = new Map<string, PendingVfsRequest>();
	#flushScheduled = false;
	#inFlightFlushes = new Set<Promise<void>>();
	#inFlightLoads = new Map<string, Promise<Uint8Array>>();

	constructor() {
		this.#seedRootDirs();
	}

	#seedRootDirs(): void {
		const now = Date.now();
		const dirs = [
			"/",
			"/workspace",
			"/tmp",
			"/workspace/.omp",
			"/workspace/.omp/agent",
			this.#worktreeRoot,
			this.#ompConfigRoot,
			`${this.#ompConfigRoot}/agent`,
		];
		for (const rawDir of dirs) {
			const dir = normalizeRawPosix(rawDir, "/");
			if (!this.#nodes.has(dir)) {
				this.#ensureParentDirs(dir, now);
				this.#nodes.set(dir, {
					kind: "dir",
					ino: this.#nextIno++,
					mode: 0o755,
					dirLoaded: false,
					atimeMs: now,
					mtimeMs: now,
					ctimeMs: now,
					birthtimeMs: now,
				});
			}
		}
	}

	reset(): void {
		this.#nodes.clear();
		this.#tombstones.clear();
		this.#negativeCache.clear();
		this.#fds.clear();
		this.#pendingWrites.length = 0;
		this.#pendingRequests.clear();
		this.#inFlightLoads.clear();
		this.#flushScheduled = false;
		this.#nextIno = 1;
		this.#nextFd = 3;
		this.#nextReqId = 1;
		this.#bridgeToken = "";
		this.#worktreeRoot = "/workspace";
		this.#ompConfigRoot = "/workspace/.omp";
		this.#seedRootDirs();
	}

	setTransport(transport: VfsTransport | null): void {
		this.#transport = transport;
	}

	getTransport(): VfsTransport | null {
		return this.#transport;
	}

	setErrorHandler(handler: VfsErrorHandler | null): void {
		this.#errorHandler = handler;
	}

	setRootAliases(aliases: { ompConfigRoot?: string; worktreeRoot?: string }): void {
		if (typeof aliases.ompConfigRoot === "string" && aliases.ompConfigRoot.trim()) {
			this.#ompConfigRoot = normalizeRawPosix(aliases.ompConfigRoot, "/");
		}
		if (typeof aliases.worktreeRoot === "string" && aliases.worktreeRoot.trim()) {
			this.#worktreeRoot = normalizeRawPosix(aliases.worktreeRoot, "/");
		}
		this.#seedRootDirs();
	}

	getRootAliases(): { ompConfigRoot: string; worktreeRoot: string } {
		return {
			ompConfigRoot: this.#ompConfigRoot,
			worktreeRoot: this.#worktreeRoot,
		};
	}

	#normalizePath(input: unknown): string {
		const norm = normalizeRawPosix(input, this.#worktreeRoot);
		if (norm === this.#ompConfigRoot || norm.startsWith(`${this.#ompConfigRoot}/`)) {
			return norm;
		}
		if (norm === this.#worktreeRoot || norm.startsWith(`${this.#worktreeRoot}/`)) {
			return norm;
		}
		if (this.#ompConfigRoot !== "/workspace/.omp" && (norm === "/workspace/.omp" || norm.startsWith("/workspace/.omp/"))) {
			return `${this.#ompConfigRoot}${norm.slice("/workspace/.omp".length)}`;
		}
		if (this.#worktreeRoot !== "/workspace" && (norm === "/workspace" || norm.startsWith("/workspace/"))) {
			return `${this.#worktreeRoot}${norm.slice("/workspace".length)}`;
		}
		return norm;
	}

	setBridgeConfig(config: { token?: string; baseUrl?: string }): void {
		if (typeof config.token === "string") this.#bridgeToken = config.token;
		if (typeof config.baseUrl === "string" && config.baseUrl) this.#bridgeBaseUrl = config.baseUrl.replace(/\/+$/, "");
	}

	getBridgeConfig(): { token: string; baseUrl: string } {
		return {
			token: this.#bridgeToken,
			baseUrl: this.#bridgeBaseUrl,
		};
	}

	resolvePath(input: unknown): string {
		return this.#normalizePath(input);
	}

	setSyncFallback(fn: VfsSyncFallback | null): void {
		this.#syncFallback = fn;
	}

	#trackPendingRequest(msg: VfsRpcMessage, resolve?: (result: Record<string, unknown>) => void, reject?: (err: Error) => void): VfsRpcMessage {
		const requestId = msg.requestId && msg.requestId.length > 0 ? msg.requestId : `vfs-${this.#nextReqId++}`;
		const withId: VfsRpcMessage = { ...msg, requestId };
		this.#pendingRequests.set(requestId, { msg: withId, resolve, reject });
		// Bound fire-and-forget write history when no host sends vfs.result replies (e.g. headless unit tests).
		if (this.#pendingRequests.size > 2000) {
			for (const [k, pending] of this.#pendingRequests) {
				if (!pending.resolve && !pending.reject) {
					this.#pendingRequests.delete(k);
					if (this.#pendingRequests.size <= 1500) break;
				}
			}
		}
		return withId;
	}

	#sendRpc(msg: VfsRpcMessage, resolve?: (result: Record<string, unknown>) => void, reject?: (err: Error) => void): Promise<void> {
		const withId = this.#trackPendingRequest(msg, resolve, reject);
		const transport =
			this.#transport ??
			((payload: VfsRpcMessage) => {
				const handler = (globalThis as any).webkit?.messageHandlers?.vaOmp;
				if (handler && typeof handler.postMessage === "function") {
					handler.postMessage(payload);
				}
			});
		try {
			const res = transport(withId);
			if (res && typeof (res as Promise<void>).then === "function") {
				return res as Promise<void>;
			}
		} catch {
			// Write-through RPC errors are non-fatal for optimistic in-memory VFS.
		}
		return Promise.resolve();
	}

	asyncOp(op: string, params: Record<string, unknown> = {}): Promise<Record<string, unknown>> {
		return new Promise((resolve, reject) => {
			const msg: VfsRpcMessage = { ...params, type: "vfs.asyncOp", op };
			void this.#sendRpc(msg, resolve, reject);
		});
	}

	#invalidatePaths(paths: Array<string | undefined>): void {
		for (const raw of paths) {
			if (!raw) continue;
			const norm = normalizeRawPosix(raw, "/");
			const prefix = norm === "/" ? "/" : `${norm}/`;
			for (const key of [...this.#nodes.keys()]) {
				if (key === norm || key.startsWith(prefix)) {
					this.#nodes.delete(key);
				}
			}
			for (const key of [...this.#tombstones]) {
				if (key === norm || key.startsWith(prefix)) {
					this.#tombstones.delete(key);
				}
			}
			for (const key of [...this.#negativeCache]) {
				const colonIdx = key.indexOf(":");
				const cachedPath = colonIdx >= 0 ? key.slice(colonIdx + 1) : key;
				if (cachedPath === norm || cachedPath.startsWith(prefix)) {
					this.#negativeCache.delete(key);
				}
			}
		}
	}

	handleVfsResult(payload: Record<string, unknown>): void {
		if (!payload || typeof payload !== "object") return;
		const requestId = typeof payload.requestId === "string" ? payload.requestId : "";
		const pending = requestId ? this.#pendingRequests.get(requestId) : undefined;
		if (requestId) {
			this.#pendingRequests.delete(requestId);
		}

		const ok = payload.ok !== false;
		if (ok) {
			pending?.resolve?.(payload);
			return;
		}

		const code = typeof payload.code === "string" ? payload.code : payload.denied ? "EACCES" : "EIO";
		const message = typeof payload.error === "string" ? payload.error : `${code}: VFS operation failed`;
		const op =
			pending?.msg.type === "vfs.asyncOp"
				? pending.msg.op
				: (pending?.msg.type ?? (typeof payload.op === "string" ? payload.op : "vfs"));
		const candidatePaths: Array<string | undefined> = [];
		if (pending?.msg) {
			if ("path" in pending.msg && typeof pending.msg.path === "string") candidatePaths.push(pending.msg.path);
			if ("oldPath" in pending.msg && typeof pending.msg.oldPath === "string") candidatePaths.push(pending.msg.oldPath);
			if ("newPath" in pending.msg && typeof pending.msg.newPath === "string") candidatePaths.push(pending.msg.newPath);
		}
		if (typeof payload.path === "string") candidatePaths.push(payload.path);

		this.#invalidatePaths(candidatePaths);

		const primaryPath = candidatePaths.find(Boolean);
		const fsErr = makeFsError(code, op, primaryPath ?? "", message);
		pending?.reject?.(fsErr);

		const errEvent: VfsErrorEvent = {
			requestId,
			op,
			path: primaryPath,
			code,
			message,
			denied: Boolean(payload.denied),
			sensitive: Boolean(payload.sensitive),
			payload,
		};
		if (this.#errorHandler) {
			this.#errorHandler(errEvent);
		} else if (typeof console !== "undefined" && typeof console.warn === "function") {
			console.warn(`[VfsStore] ${op} failed (${code}): ${message}`);
		}
	}

	#enqueueWrite(msg: VfsRpcMessage): void {
		const last = this.#pendingWrites[this.#pendingWrites.length - 1];
		if (last && last.type === "vfs.append" && msg.type === "vfs.append" && last.path === msg.path) {
			const combined = new Uint8Array(last.byteLength + msg.byteLength);
			combined.set(base64ToBytes(last.contentBase64), 0);
			combined.set(base64ToBytes(msg.contentBase64), last.byteLength);
			last.contentBase64 = bytesToBase64(combined);
			last.byteLength = combined.byteLength;
			last.mtimeMs = msg.mtimeMs;
		} else if (last && last.type === "vfs.write" && msg.type === "vfs.append" && last.path === msg.path) {
			const combined = new Uint8Array(last.byteLength + msg.byteLength);
			combined.set(base64ToBytes(last.contentBase64), 0);
			combined.set(base64ToBytes(msg.contentBase64), last.byteLength);
			last.contentBase64 = bytesToBase64(combined);
			last.byteLength = combined.byteLength;
			last.mtimeMs = msg.mtimeMs;
		} else if (last && (last.type === "vfs.write" || last.type === "vfs.append") && msg.type === "vfs.write" && last.path === msg.path) {
			this.#pendingWrites[this.#pendingWrites.length - 1] = msg;
		} else {
			this.#pendingWrites.push(msg);
		}
		if (!this.#flushScheduled) {
			this.#flushScheduled = true;
			queueMicrotask(() => {
				void this.flushWrites();
			});
		}
	}

	async flushWrites(): Promise<void> {
		this.#flushScheduled = false;
		while (this.#pendingWrites.length > 0) {
			const batch = this.#pendingWrites.splice(0, this.#pendingWrites.length);
			const run = (async () => {
				for (const msg of batch) {
					await this.#sendRpc(msg);
				}
			})();
			this.#inFlightFlushes.add(run);
			try {
				await run;
			} finally {
				this.#inFlightFlushes.delete(run);
			}
		}
		if (this.#inFlightFlushes.size > 0) {
			await Promise.all([...this.#inFlightFlushes]);
		}
	}

	#ensureParentDirs(normPath: string, now = Date.now()): void {
		const parts = normPath.split("/").filter(Boolean);
		let cur = "";
		for (let i = 0; i < parts.length - 1; i++) {
			cur += `/${parts[i]}`;
			this.#tombstones.delete(cur);
			this.#negativeCache.delete(cur);
			if (!this.#nodes.has(cur)) {
				this.#nodes.set(cur, {
					kind: "dir",
					ino: this.#nextIno++,
					mode: 0o755,
					dirLoaded: false,
					atimeMs: now,
					mtimeMs: now,
					ctimeMs: now,
					birthtimeMs: now,
				});
			}
		}
	}

	#putFileInMemory(
		normPath: string,
		bytes: Uint8Array,
		mtimeMs = Date.now(),
		mode = 0o644,
		preserveIno = true,
		contentLoaded = true,
		reportedSize?: number,
	): InternalFileNode {
		this.#ensureParentDirs(normPath, mtimeMs);
		this.#tombstones.delete(normPath);
		this.#negativeCache.delete(normPath);
		const existing = this.#nodes.get(normPath);
		const ino = preserveIno && existing ? existing.ino : this.#nextIno++;
		const birthtimeMs = existing ? existing.birthtimeMs : mtimeMs;
		const node: InternalFileNode = {
			kind: "file",
			ino,
			mode: existing && existing.kind === "file" ? existing.mode : mode & 0o7777,
			data: bytes,
			contentLoaded,
			reportedSize: contentLoaded ? bytes.byteLength : reportedSize,
			atimeMs: mtimeMs,
			mtimeMs,
			ctimeMs: mtimeMs,
			birthtimeMs,
		};
		this.#nodes.set(normPath, node);
		for (const fdEntry of this.#fds.values()) {
			if (fdEntry.path === normPath && fdEntry.node !== node) {
				fdEntry.node = node;
			}
		}
		return node;
	}

	#putDirInMemory(normPath: string, mtimeMs = Date.now(), mode = 0o755, dirLoaded = false): InternalDirNode {
		this.#ensureParentDirs(normPath, mtimeMs);
		this.#tombstones.delete(normPath);
		this.#negativeCache.delete(normPath);
		const existing = this.#nodes.get(normPath);
		if (existing && existing.kind === "dir") {
			if (dirLoaded) existing.dirLoaded = true;
			return existing;
		}
		const node: InternalDirNode = {
			kind: "dir",
			ino: this.#nextIno++,
			mode: mode & 0o7777,
			dirLoaded,
			atimeMs: mtimeMs,
			mtimeMs,
			ctimeMs: mtimeMs,
			birthtimeMs: mtimeMs,
		};
		this.#nodes.set(normPath, node);
		for (const fdEntry of this.#fds.values()) {
			if (fdEntry.path === normPath && fdEntry.node !== node) {
				fdEntry.node = node;
			}
		}
		return node;
	}

	#putSymlinkInMemory(normPath: string, target: string, mtimeMs = Date.now(), mode = 0o777): InternalSymlinkNode {
		this.#ensureParentDirs(normPath, mtimeMs);
		this.#tombstones.delete(normPath);
		this.#negativeCache.delete(normPath);
		const node: InternalSymlinkNode = {
			kind: "symlink",
			ino: this.#nextIno++,
			mode: mode & 0o7777,
			target,
			atimeMs: mtimeMs,
			mtimeMs,
			ctimeMs: mtimeMs,
			birthtimeMs: mtimeMs,
		};
		this.#nodes.set(normPath, node);
		for (const fdEntry of this.#fds.values()) {
			if (fdEntry.path === normPath && fdEntry.node !== node) {
				fdEntry.node = node;
			}
		}
		return node;
	}

	hydrate(payload: VfsHydratePayload): void {
		if (!payload || typeof payload !== "object") return;
		if (!Array.isArray(payload)) {
			const structuredCfg = payload as {
				ompConfigRoot?: string;
				worktreeRoot?: string;
				bridgeToken?: string;
				bridgeBaseUrl?: string;
			};
			if (typeof structuredCfg.bridgeToken === "string" || typeof structuredCfg.bridgeBaseUrl === "string") {
				this.setBridgeConfig({
					token: structuredCfg.bridgeToken,
					baseUrl: structuredCfg.bridgeBaseUrl,
				});
			}
			if (typeof structuredCfg.ompConfigRoot === "string" || typeof structuredCfg.worktreeRoot === "string") {
				this.setRootAliases({
					ompConfigRoot: structuredCfg.ompConfigRoot,
					worktreeRoot: structuredCfg.worktreeRoot,
				});
			}
		}

		const applyEntry = (rawPath: string, input: VfsHydrateFileInput | VfsHydrateEntry) => {
			const norm = this.#normalizePath(rawPath);
			if (typeof input === "string") {
				this.#putFileInMemory(norm, textEncoder.encode(input), Date.now(), 0o644, true, true);
				return;
			}
			if (input instanceof Uint8Array) {
				this.#putFileInMemory(norm, input.slice(), Date.now(), 0o644, true, true);
				return;
			}
			const kind: VfsNodeKind =
				input.kind ??
				(input.isSymbolicLink
					? "symlink"
					: typeof input.isDirectory === "boolean"
						? (input.isDirectory ? "dir" : "file")
						: input.target !== undefined
							? "symlink"
							: "file");
			const mtime = input.mtimeMs ?? Date.now();
			if (kind === "dir") {
				this.#putDirInMemory(norm, mtime, input.mode ?? 0o755, true);
				return;
			}
			if (kind === "symlink") {
				this.#putSymlinkInMemory(norm, input.target ?? "", mtime, input.mode ?? 0o777);
				return;
			}
			const b64 = input.contentBase64 ?? input.base64;
			if (b64 !== undefined) {
				this.#putFileInMemory(norm, base64ToBytes(b64), mtime, input.mode ?? 0o644, true, true);
				return;
			}
			const hasInlineData = input.content !== undefined || ("data" in input && input.data !== undefined);
			if (hasInlineData) {
				const rawData = input.content ?? ("data" in input ? input.data : undefined) ?? "";
				let bytes: Uint8Array;
				if (rawData instanceof Uint8Array) {
					bytes = rawData.slice();
				} else {
					const enc = "encoding" in input && input.encoding === "base64" ? "base64" : "utf8";
					bytes = enc === "base64" ? base64ToBytes(rawData) : textEncoder.encode(rawData);
				}
				this.#putFileInMemory(norm, bytes, mtime, input.mode ?? 0o644, true, true);
				return;
			}
			this.#putFileInMemory(norm, new Uint8Array(0), mtime, input.mode ?? 0o644, true, false, input.size);
		};

		if (Array.isArray(payload)) {
			for (const entry of payload) applyEntry(entry.path, entry);
			return;
		}
		if (
			"files" in payload ||
			"dirs" in payload ||
			"symlinks" in payload ||
			"entries" in payload ||
			"ompConfigRoot" in payload ||
			"worktreeRoot" in payload ||
			"bridgeToken" in payload ||
			"bridgeBaseUrl" in payload ||
			"root" in payload
		) {
			const structured = payload as {
				dirs?: string[];
				files?: Record<string, VfsHydrateFileInput>;
				symlinks?: Record<string, string>;
				entries?: VfsHydrateEntry[];
			};
			for (const dir of structured.dirs ?? []) {
				this.#putDirInMemory(this.#normalizePath(dir), Date.now(), 0o755, true);
			}
			for (const [p, val] of Object.entries(structured.files ?? {})) {
				applyEntry(p, val);
			}
			for (const [p, target] of Object.entries(structured.symlinks ?? {})) {
				this.#putSymlinkInMemory(this.#normalizePath(p), target);
			}
			for (const entry of structured.entries ?? []) {
				applyEntry(entry.path, entry);
			}
			return;
		}
		for (const [p, val] of Object.entries(payload as Record<string, VfsHydrateFileInput>)) {
			applyEntry(p, val);
		}
	}

	applyExternalChange(rawPath: string, entry: VfsExternalChangeEntry): void {
		const norm = this.#normalizePath(rawPath);
		if (!entry || entry.kind === "deleted" || entry.deleted) {
			this.#removeTreeInMemory(norm);
			return;
		}
		const kind: VfsNodeKind =
			entry.kind ??
			(entry.isSymbolicLink
				? "symlink"
				: typeof entry.isDirectory === "boolean"
					? (entry.isDirectory ? "dir" : "file")
					: entry.target !== undefined
						? "symlink"
						: "file");
		const mtime = entry.mtimeMs ?? Date.now();
		if (kind === "dir") {
			this.#putDirInMemory(norm, mtime, entry.mode ?? 0o755, false);
			return;
		}
		if (kind === "symlink") {
			this.#putSymlinkInMemory(norm, entry.target ?? "", mtime, entry.mode ?? 0o777);
			return;
		}
		const b64 = entry.contentBase64 ?? entry.base64;
		if (b64 !== undefined) {
			this.#putFileInMemory(norm, base64ToBytes(b64), mtime, entry.mode ?? 0o644, true, true);
			return;
		}
		if (entry.content !== undefined) {
			const bytes = entry.content instanceof Uint8Array ? entry.content.slice() : textEncoder.encode(entry.content);
			this.#putFileInMemory(norm, bytes, mtime, entry.mode ?? 0o644, true, true);
			return;
		}
		this.#putFileInMemory(norm, new Uint8Array(0), mtime, entry.mode ?? 0o644, true, false, entry.size);
	}

	#removeTreeInMemory(norm: string): void {
		const prefix = norm === "/" ? "/" : `${norm}/`;
		for (const key of [...this.#nodes.keys()]) {
			if (key === norm || key.startsWith(prefix)) {
				this.#nodes.delete(key);
				this.#tombstones.add(key);
			}
		}
		this.#tombstones.add(norm);
	}

	#isTombstoned(norm: string): boolean {
		if (this.#tombstones.has(norm)) return true;
		let cur = parentDirOf(norm);
		while (cur !== "/") {
			if (this.#tombstones.has(cur)) return true;
			cur = parentDirOf(cur);
		}
		return false;
	}

	/** Layer 2: synchronous GET-only XHR cache-miss fallback (or injected sync fallback). */
	#layer2Query(op: VfsSyncFallbackOp, normPath: string): VfsSyncFallbackResult | null {
		if (this.#isTombstoned(normPath) || this.#negativeCache.has(`${op}:${normPath}`)) return null;
		if (this.#syncFallback) {
			const res = this.#syncFallback(op, normPath);
			if (!res || !res.found) {
				this.#negativeCache.add(`${op}:${normPath}`);
				return null;
			}
			this.#ingestLayer2Result(op, normPath, res);
			return res;
		}
		// Never fire unauthenticated sync XHRs when bridgeToken is empty (M6 safety).
		if (!this.#bridgeToken) return null;
		const XHR = (globalThis as any).XMLHttpRequest;
		if (typeof XHR !== "function") return null;
		try {
			const xhr = new XHR();
			xhr.open("GET", `${this.#bridgeBaseUrl}/${op}`, false);
			xhr.setRequestHeader("X-VA-Bridge-Token", this.#bridgeToken);
			xhr.setRequestHeader("X-VA-VFS-Path", toBase64Url(normPath));
			xhr.send(null);
			if (xhr.status === 404) {
				this.#negativeCache.add(`${op}:${normPath}`);
				return null;
			}
			if (xhr.status < 200 || xhr.status >= 300) return null;
			const text = typeof xhr.responseText === "string" ? xhr.responseText : "";
			let rawObj: unknown;
			try {
				rawObj = JSON.parse(text);
			} catch {
				return null;
			}
			if (!rawObj || typeof rawObj !== "object" || Array.isArray(rawObj)) return null;
			const obj = rawObj as Record<string, unknown>;
			if (obj.found === false) {
				this.#negativeCache.add(`${op}:${normPath}`);
				return null;
			}
			if (op === "read" && typeof obj.contentBase64 !== "string" && obj.content === undefined) {
				return null;
			}
			const parsed: VfsSyncFallbackResult = { ...(obj as Omit<VfsSyncFallbackResult, "found">), found: true };
			this.#ingestLayer2Result(op, normPath, parsed);
			return parsed;
		} catch {
			return null;
		}
	}

	#ingestLayer2Result(op: VfsSyncFallbackOp, normPath: string, res: VfsSyncFallbackResult): void {
		if (op === "realpath") return;
		const mtime = res.mtimeMs ?? Date.now();
		const kind = resolveResultKind(res, op);
		if (op === "read" || kind === "file") {
			if (res.contentBase64 !== undefined || res.content !== undefined) {
				const bytes =
					res.contentBase64 !== undefined
						? base64ToBytes(res.contentBase64)
						: res.content instanceof Uint8Array
							? res.content.slice()
							: textEncoder.encode(res.content ?? "");
				this.#putFileInMemory(normPath, bytes, mtime, res.mode ?? 0o644, true, true);
			} else if (op === "stat") {
				const existing = this.#nodes.get(normPath);
				if (existing && existing.kind === "file") {
					existing.mtimeMs = mtime;
					if (res.mode !== undefined) existing.mode = res.mode & 0o7777;
					if (!existing.contentLoaded && res.size !== undefined) existing.reportedSize = res.size;
				} else {
					this.#putFileInMemory(normPath, new Uint8Array(0), mtime, res.mode ?? 0o644, true, false, res.size);
				}
			}
		} else if (kind === "dir" || op === "readdir") {
			const dirNode = this.#putDirInMemory(normPath, mtime, res.mode ?? 0o755, op === "readdir");
			if (op === "readdir") dirNode.dirLoaded = true;
			const childItems: Array<{ name: string; kind: VfsNodeKind }> = [];
			const seenNames = new Set<string>();
			if (Array.isArray(res.withFileTypes)) {
				for (const item of res.withFileTypes) {
					if (!item || typeof item.name !== "string") continue;
					seenNames.add(item.name);
					childItems.push({ name: item.name, kind: resolveResultKind(item) ?? "file" });
				}
			}
			for (const entry of res.entries ?? []) {
				const name = typeof entry === "string" ? entry : entry.name;
				if (!name || seenNames.has(name)) continue;
				seenNames.add(name);
				const entryKind = typeof entry === "string" ? "file" : (resolveResultKind(entry) ?? "file");
				childItems.push({ name, kind: entryKind });
			}
			for (const child of childItems) {
				if (!child.name || child.name === "." || child.name === "..") continue;
				const childPath = normPath === "/" ? `/${child.name}` : `${normPath}/${child.name}`;
				if (!this.#nodes.has(childPath) && !this.#isTombstoned(childPath)) {
					if (child.kind === "dir") this.#putDirInMemory(childPath, mtime, 0o755, false);
					else if (child.kind === "symlink") this.#putSymlinkInMemory(childPath, "", mtime);
					else this.#putFileInMemory(childPath, new Uint8Array(0), mtime, 0o644, true, false);
				}
			}
		} else if (kind === "symlink") {
			this.#putSymlinkInMemory(normPath, res.target ?? "", mtime, res.mode ?? 0o777);
		}
	}

	#resolveNode(rawPath: string, followFinalSymlink: boolean, needContent = false): { normPath: string; node: InternalNode } | null {
		let cur = this.#normalizePath(rawPath);
		for (let hops = 0; hops < 20; hops++) {
			let node = this.#nodes.get(cur);
			if (!node) {
				this.#layer2Query(needContent ? "read" : "stat", cur);
				node = this.#nodes.get(cur);
			}
			if (!node) return null;
			if (node.kind === "symlink" && followFinalSymlink) {
				const next = node.target.startsWith("/") ? this.#normalizePath(node.target) : this.#normalizePath(`${parentDirOf(cur)}/${node.target}`);
				cur = next;
				continue;
			}
			if (needContent && node.kind === "file" && !node.contentLoaded) {
				this.#layer2Query("read", cur);
				node = this.#nodes.get(cur) ?? node;
			}
			return { normPath: cur, node };
		}
		throw makeFsError("ELOOP", "stat", String(rawPath));
	}

	existsSync(p: unknown): boolean {
		return this.#resolveNode(String(p), true) !== null;
	}

	peekStatSync(p: unknown): VfsStats | null {
		const norm = this.#normalizePath(p);
		if (this.#isTombstoned(norm)) return null;
		const node = this.#nodes.get(norm);
		return node ? new VfsStats(node) : null;
	}

	peekReadFileUtf8Sync(p: unknown): string | null {
		const norm = this.#normalizePath(p);
		if (this.#isTombstoned(norm)) return null;
		const node = this.#nodes.get(norm);
		if (!node || node.kind !== "file" || !node.contentLoaded) return null;
		return textDecoder.decode(node.data);
	}

	statSync(p: unknown, opts?: { bigint?: boolean; throwIfNoEntry?: boolean }): VfsStats | VfsBigIntStats | undefined {
		const hit = this.#resolveNode(String(p), true);
		if (!hit) {
			if (opts?.throwIfNoEntry === false) return undefined;
			throw makeFsError("ENOENT", "stat", String(p));
		}
		return opts?.bigint ? new VfsBigIntStats(hit.node) : new VfsStats(hit.node);
	}

	lstatSync(p: unknown, opts?: { bigint?: boolean; throwIfNoEntry?: boolean }): VfsStats | VfsBigIntStats | undefined {
		const hit = this.#resolveNode(String(p), false);
		if (!hit) {
			if (opts?.throwIfNoEntry === false) return undefined;
			throw makeFsError("ENOENT", "lstat", String(p));
		}
		return opts?.bigint ? new VfsBigIntStats(hit.node) : new VfsStats(hit.node);
	}

	realpathSync(p: unknown): string {
		const hit = this.#resolveNode(String(p), true);
		if (hit) return hit.normPath;
		const norm = this.#normalizePath(p);
		const l2 = this.#layer2Query("realpath", norm);
		const resolved = l2?.path ?? l2?.realpath;
		if (resolved) return this.#normalizePath(resolved);
		throw makeFsError("ENOENT", "realpath", String(p));
	}

	readlinkSync(p: unknown): string {
		const hit = this.#resolveNode(String(p), false);
		if (!hit) throw makeFsError("ENOENT", "readlink", String(p));
		if (hit.node.kind !== "symlink") throw makeFsError("EINVAL", "readlink", String(p));
		return hit.node.target;
	}

	accessSync(p: unknown): void {
		const hit = this.#resolveNode(String(p), true);
		if (!hit) throw makeFsError("ENOENT", "access", String(p));
	}

	#assertContentLoaded(node: InternalFileNode, syscall: string, targetPath: string): void {
		if (!node.contentLoaded && (node.reportedSize ?? 0) > 0) {
			const code = (node.reportedSize ?? 0) > 1_048_576 ? "EFBIG" : "EIO";
			throw makeFsError(code, syscall, targetPath);
		}
	}

	async ensureFileLoadedAsync(rawPath: unknown): Promise<Uint8Array> {
		const norm = this.#normalizePath(rawPath);
		const hit = this.#resolveNode(norm, true, false);
		if (!hit) {
			throw makeFsError("ENOENT", "open", String(rawPath));
		}
		if (hit.node.kind === "dir") throw makeFsError("EISDIR", "read", String(rawPath));
		if (hit.node.kind === "file" && hit.node.contentLoaded) {
			return hit.node.data;
		}

		const targetPath = hit.normPath;
		const existingLoad = this.#inFlightLoads.get(targetPath);
		if (existingLoad) {
			return existingLoad;
		}

		const loadPromise = (async (): Promise<Uint8Array> => {
			// In unit tests with an explicit sync fallback, try sync read first so passive write-spy transports never hang.
			if (this.#syncFallback) {
				const syncRes = this.#layer2Query("read", targetPath);
				if (syncRes) {
					const loaded = this.#nodes.get(targetPath);
					if (loaded && loaded.kind === "file" && loaded.contentLoaded) {
						return loaded.data;
					}
				}
			}

			const hasAsyncTransport =
				this.#transport !== null ||
				typeof (globalThis as any).webkit?.messageHandlers?.vaOmp?.postMessage === "function";

			if (hasAsyncTransport) {
				const result = await this.asyncOp("read", { path: targetPath });
				if (this.#isTombstoned(targetPath)) {
					throw makeFsError("ENOENT", "open", String(rawPath));
				}
				const existing = this.#nodes.get(targetPath);
				if (!existing) {
					throw makeFsError("ENOENT", "open", String(rawPath));
				}
				if (existing.kind === "dir") {
					throw makeFsError("EISDIR", "read", String(rawPath));
				}
				if (existing.kind === "file" && existing.contentLoaded) {
					return existing.data;
				}
				let bytes: Uint8Array | null = null;
				if (typeof result.contentBase64 === "string") {
					bytes = base64ToBytes(result.contentBase64);
				} else if (typeof result.content === "string") {
					bytes = textEncoder.encode(result.content);
				} else if (result.content instanceof Uint8Array) {
					bytes = result.content.slice();
				}
				if (bytes !== null && existing.kind === "file" && !existing.contentLoaded) {
					const mtime = typeof result.mtimeMs === "number" ? result.mtimeMs : existing.mtimeMs;
					const mode = typeof result.mode === "number" ? result.mode : existing.mode;
					this.#putFileInMemory(targetPath, bytes, mtime, mode, true, true);
					return bytes;
				}
			}

			// Fallback to Layer 2 sync read (e.g. XHR or when no async transport is wired)
			this.#layer2Query("read", targetPath);
			if (this.#isTombstoned(targetPath)) throw makeFsError("ENOENT", "open", String(rawPath));
			const afterSync = this.#nodes.get(targetPath);
			if (!afterSync) throw makeFsError("ENOENT", "open", String(rawPath));
			if (afterSync.kind === "dir") throw makeFsError("EISDIR", "read", String(rawPath));
			if (afterSync.kind === "file") {
				this.#assertContentLoaded(afterSync, "read", targetPath);
			}
			return afterSync.data;
		})();

		this.#inFlightLoads.set(targetPath, loadPromise);
		try {
			return await loadPromise;
		} finally {
			if (this.#inFlightLoads.get(targetPath) === loadPromise) {
				this.#inFlightLoads.delete(targetPath);
			}
		}
	}

	async ensureFdLoadedAsync(fd: number): Promise<Uint8Array> {
		const entry = this.#fds.get(fd);
		if (!entry || !entry.readable) throw makeFsError("EBADF", "read", String(fd));
		if (entry.node.contentLoaded) return entry.node.data;
		const data = await this.ensureFileLoadedAsync(entry.path);
		const refreshed = this.#nodes.get(entry.path);
		if (refreshed && refreshed.kind === "file") {
			entry.node = refreshed;
		}
		return data;
	}

	readFileSync(pOrFd: unknown, options?: string | { encoding?: string | null }): Buffer | string {
		let bytes: Uint8Array;
		if (typeof pOrFd === "number") {
			const entry = this.#fds.get(pOrFd);
			if (!entry || !entry.readable) throw makeFsError("EBADF", "read", String(pOrFd));
			if (!entry.node.contentLoaded) {
				this.#layer2Query("read", entry.path);
				const refreshed = this.#nodes.get(entry.path);
				if (refreshed && refreshed.kind === "file") {
					entry.node = refreshed;
				}
				this.#assertContentLoaded(entry.node, "read", entry.path);
			}
			bytes = entry.node.data.slice();
		} else {
			const hit = this.#resolveNode(String(pOrFd), true, true);
			if (!hit) throw makeFsError("ENOENT", "open", String(pOrFd));
			if (hit.node.kind === "dir") throw makeFsError("EISDIR", "read", String(pOrFd));
			const fileNode = hit.node as InternalFileNode;
			this.#assertContentLoaded(fileNode, "read", hit.normPath);
			bytes = fileNode.data.slice();
		}
		const encoding = typeof options === "string" ? options : options?.encoding;
		if (encoding) {
			return Buffer.from(bytes).toString(encoding);
		}
		return Buffer.from(bytes);
	}

	#writeToFdEntry(entry: OpenFd, bytes: Uint8Array, writePos: number | null, now = Date.now()): void {
		const targetPos = entry.appendOnly ? entry.node.data.byteLength : (writePos ?? entry.position);
		const isPureAppend = targetPos === entry.node.data.byteLength;

		if (targetPos + bytes.byteLength > entry.node.data.byteLength) {
			const grown = new Uint8Array(targetPos + bytes.byteLength);
			grown.set(entry.node.data, 0);
			grown.set(bytes, targetPos);
			entry.node.data = grown;
		} else {
			entry.node.data.set(bytes, targetPos);
		}
		entry.node.contentLoaded = true;
		entry.node.reportedSize = entry.node.data.byteLength;
		entry.node.mtimeMs = now;
		entry.node.ctimeMs = now;
		if (entry.appendOnly || writePos === null) {
			entry.position = targetPos + bytes.byteLength;
		}

		if (isPureAppend) {
			this.#enqueueWrite({
				type: "vfs.append",
				path: entry.path,
				contentBase64: bytesToBase64(bytes),
				byteLength: bytes.byteLength,
				mtimeMs: now,
			});
		} else {
			this.#enqueueWrite({
				type: "vfs.write",
				path: entry.path,
				contentBase64: bytesToBase64(entry.node.data),
				byteLength: entry.node.data.byteLength,
				mtimeMs: now,
			});
		}
	}

	writeFileSync(pOrFd: unknown, data: string | ArrayBufferView | ArrayBuffer, options?: string | { encoding?: string | null; mode?: number }): void {
		const encoding = typeof options === "string" ? options : options?.encoding ?? "utf8";
		const bytes = toUint8Array(data, encoding);
		const now = Date.now();
		if (typeof pOrFd === "number") {
			if (pOrFd === 1 || pOrFd === 2) return;
			const entry = this.#fds.get(pOrFd);
			if (!entry || !entry.writable) throw makeFsError("EBADF", "write", String(pOrFd));
			this.#writeToFdEntry(entry, bytes, null, now);
			return;
		}
		const norm = this.#normalizePath(pOrFd);
		const parent = parentDirOf(norm);
		const parentHit = this.#resolveNode(parent, true);
		if (!parentHit || parentHit.node.kind !== "dir") {
			throw makeFsError("ENOENT", "open", String(pOrFd));
		}
		const existing = this.#resolveNode(norm, true);
		if (existing && existing.node.kind === "dir") throw makeFsError("EISDIR", "open", String(pOrFd));
		const mode = typeof options === "object" && options?.mode !== undefined ? options.mode : 0o644;
		this.#putFileInMemory(norm, bytes, now, mode, true, true);
		this.#enqueueWrite({
			type: "vfs.write",
			path: norm,
			contentBase64: bytesToBase64(bytes),
			byteLength: bytes.byteLength,
			mtimeMs: now,
		});
	}

	appendFileSync(pOrFd: unknown, data: string | ArrayBufferView | ArrayBuffer, options?: string | { encoding?: string | null; mode?: number }): void {
		const encoding = typeof options === "string" ? options : options?.encoding ?? "utf8";
		const appendBytes = toUint8Array(data, encoding);
		const now = Date.now();
		if (typeof pOrFd === "number") {
			const entry = this.#fds.get(pOrFd);
			if (!entry || !entry.writable) throw makeFsError("EBADF", "write", String(pOrFd));
			const merged = new Uint8Array(entry.node.data.byteLength + appendBytes.byteLength);
			merged.set(entry.node.data, 0);
			merged.set(appendBytes, entry.node.data.byteLength);
			entry.node.data = merged;
			entry.node.contentLoaded = true;
			entry.node.reportedSize = merged.byteLength;
			entry.node.mtimeMs = now;
			entry.node.ctimeMs = now;
			this.#enqueueWrite({
				type: "vfs.append",
				path: entry.path,
				contentBase64: bytesToBase64(appendBytes),
				byteLength: appendBytes.byteLength,
				mtimeMs: now,
			});
			return;
		}
		const norm = this.#normalizePath(pOrFd);
		const parentHit = this.#resolveNode(parentDirOf(norm), true);
		if (!parentHit || parentHit.node.kind !== "dir") throw makeFsError("ENOENT", "open", String(pOrFd));
		const existing = this.#resolveNode(norm, true, true);
		if (existing && existing.node.kind === "dir") throw makeFsError("EISDIR", "open", String(pOrFd));
		const prev = existing && existing.node.kind === "file" ? existing.node.data : new Uint8Array(0);
		const merged = new Uint8Array(prev.byteLength + appendBytes.byteLength);
		merged.set(prev, 0);
		merged.set(appendBytes, prev.byteLength);
		const mode = typeof options === "object" && options?.mode !== undefined ? options.mode : 0o644;
		this.#putFileInMemory(norm, merged, now, mode, true, true);
		this.#enqueueWrite({
			type: "vfs.append",
			path: norm,
			contentBase64: bytesToBase64(appendBytes),
			byteLength: appendBytes.byteLength,
			mtimeMs: now,
		});
	}

	mkdirSync(p: unknown, options?: number | { recursive?: boolean; mode?: number }): string | undefined {
		const norm = this.#normalizePath(p);
		const recursive = typeof options === "object" ? Boolean(options?.recursive) : false;
		const mode = typeof options === "number" ? options : options?.mode ?? 0o755;
		const existing = this.#nodes.get(norm);
		if (existing) {
			if (!recursive) throw makeFsError("EEXIST", "mkdir", String(p));
			if (existing.kind !== "dir") throw makeFsError("EEXIST", "mkdir", String(p));
			return undefined;
		}
		const parent = parentDirOf(norm);
		if (!recursive) {
			const parentHit = this.#resolveNode(parent, true);
			if (!parentHit) throw makeFsError("ENOENT", "mkdir", String(p));
			if (parentHit.node.kind !== "dir") throw makeFsError("ENOTDIR", "mkdir", String(p));
		}
		const now = Date.now();
		this.#putDirInMemory(norm, now, mode, true);
		this.#enqueueWrite({ type: "vfs.mkdir", path: norm, recursive, mode });
		return recursive ? norm : undefined;
	}

	mkdtempSync(prefix: string): string {
		const suffix = Math.random().toString(36).slice(2, 8);
		const dirPath = this.#normalizePath(`${prefix}${suffix}`);
		this.mkdirSync(dirPath, { recursive: true });
		return dirPath;
	}

	readdirSync(p: unknown, options?: string | { withFileTypes?: boolean; recursive?: boolean }): Array<string | VfsDirent> {
		const norm = this.#normalizePath(p);
		let hit = this.#resolveNode(norm, true);
		if (!hit) {
			this.#layer2Query("readdir", norm);
			hit = this.#resolveNode(norm, true);
			if (!hit) throw makeFsError("ENOENT", "scandir", String(p));
		}
		if (hit.node.kind !== "dir") {
			throw makeFsError("ENOTDIR", "scandir", String(p));
		}
		if (!hit.node.dirLoaded) {
			this.#layer2Query("readdir", hit.normPath);
		}
		const resolvedDir = hit.normPath;
		const withFileTypes = typeof options === "object" ? Boolean(options?.withFileTypes) : false;
		const recursive = typeof options === "object" ? Boolean(options?.recursive) : false;
		const prefix = resolvedDir === "/" ? "/" : `${resolvedDir}/`;
		const out: Array<string | VfsDirent> = [];
		const seen = new Set<string>();
		for (const [key, node] of this.#nodes.entries()) {
			if (!key.startsWith(prefix)) continue;
			const rest = key.slice(prefix.length);
			if (!rest) continue;
			if (!recursive && rest.includes("/")) continue;
			if (seen.has(rest)) continue;
			seen.add(rest);
			if (withFileTypes) {
				const parentP = rest.includes("/") ? `${resolvedDir}/${rest.slice(0, rest.lastIndexOf("/"))}` : resolvedDir;
				out.push(new VfsDirent(baseNameOf(key), parentP, node.kind));
			} else {
				out.push(rest);
			}
		}
		return out;
	}

	unlinkSync(p: unknown): void {
		const norm = this.#normalizePath(p);
		const hit = this.#resolveNode(norm, false);
		if (!hit) throw makeFsError("ENOENT", "unlink", String(p));
		if (hit.node.kind === "dir") throw makeFsError("EISDIR", "unlink", String(p));
		this.#nodes.delete(norm);
		this.#tombstones.add(norm);
		this.#enqueueWrite({ type: "vfs.rm", path: norm, recursive: false, force: false });
	}

	rmdirSync(p: unknown, opts?: { recursive?: boolean }): void {
		const norm = this.#normalizePath(p);
		if (norm === "/") throw makeFsError("EBUSY", "rmdir", String(p));
		const hit = this.#resolveNode(norm, false);
		if (!hit) throw makeFsError("ENOENT", "rmdir", String(p));
		if (hit.node.kind !== "dir") throw makeFsError("ENOTDIR", "rmdir", String(p));
		const prefix = `${norm}/`;
		const hasChildren = [...this.#nodes.keys()].some(k => k.startsWith(prefix));
		if (hasChildren && !opts?.recursive) throw makeFsError("ENOTEMPTY", "rmdir", String(p));
		this.#removeTreeInMemory(norm);
		this.#enqueueWrite({ type: "vfs.rm", path: norm, recursive: Boolean(opts?.recursive), force: false });
	}

	rmSync(p: unknown, options?: { recursive?: boolean; force?: boolean }): void {
		const norm = this.#normalizePath(p);
		const hit = this.#resolveNode(norm, false);
		if (!hit) {
			if (options?.force) return;
			throw makeFsError("ENOENT", "rm", String(p));
		}
		if (hit.node.kind === "dir" && !options?.recursive) {
			const prefix = norm === "/" ? "/" : `${norm}/`;
			if ([...this.#nodes.keys()].some(k => k.startsWith(prefix))) {
				throw makeFsError("ENOTEMPTY", "rm", String(p));
			}
		}
		this.#removeTreeInMemory(norm);
		this.#enqueueWrite({
			type: "vfs.rm",
			path: norm,
			recursive: Boolean(options?.recursive),
			force: Boolean(options?.force),
		});
	}

	renameSync(oldP: unknown, newP: unknown): void {
		const oldNorm = this.#normalizePath(oldP);
		const newNorm = this.#normalizePath(newP);
		const hit = this.#resolveNode(oldNorm, false);
		if (!hit) throw makeFsError("ENOENT", "rename", String(oldP));
		if (oldNorm === newNorm) return;
		const oldPrefix = oldNorm === "/" ? "/" : `${oldNorm}/`;
		if (hit.node.kind === "dir" && (oldNorm === "/" || newNorm.startsWith(oldPrefix))) {
			throw makeFsError("EINVAL", "rename", String(newP), `EINVAL: invalid argument, rename '${oldP}' -> '${newP}'`);
		}
		this.#ensureParentDirs(newNorm);
		// Remove any existing overwritten target and its stale children from #nodes before moving.
		if (this.#nodes.has(newNorm) || [...this.#nodes.keys()].some(k => k.startsWith(newNorm === "/" ? "/" : `${newNorm}/`))) {
			this.#removeTreeInMemory(newNorm);
		}
		const now = Date.now();
		if (hit.node.kind === "dir") {
			const entries = [...this.#nodes.entries()].filter(([k]) => k === oldNorm || k.startsWith(oldPrefix));
			for (const [k, node] of entries) {
				this.#nodes.delete(k);
				this.#tombstones.add(k);
				const destKey = k === oldNorm ? newNorm : `${newNorm}${k.slice(oldNorm.length)}`;
				this.#tombstones.delete(destKey);
				this.#negativeCache.delete(destKey);
				node.ctimeMs = now;
				this.#nodes.set(destKey, node);
			}
			for (const fdEntry of this.#fds.values()) {
				if (fdEntry.path === oldNorm) {
					fdEntry.path = newNorm;
				} else if (fdEntry.path.startsWith(oldPrefix)) {
					fdEntry.path = `${newNorm}${fdEntry.path.slice(oldNorm.length)}`;
				}
			}
		} else {
			this.#nodes.delete(oldNorm);
			this.#tombstones.add(oldNorm);
			this.#tombstones.delete(newNorm);
			this.#negativeCache.delete(newNorm);
			hit.node.ctimeMs = now;
			this.#nodes.set(newNorm, hit.node);
			for (const fdEntry of this.#fds.values()) {
				if (fdEntry.node === hit.node || fdEntry.path === oldNorm) fdEntry.path = newNorm;
			}
		}
		this.#enqueueWrite({ type: "vfs.rename", oldPath: oldNorm, newPath: newNorm });
	}

	copyFileSync(src: unknown, dest: unknown, mode = 0): void {
		const srcNorm = this.#normalizePath(src);
		const destNorm = this.#normalizePath(dest);
		const hit = this.#resolveNode(srcNorm, true, true);
		if (!hit) throw makeFsError("ENOENT", "copyfile", String(src));
		if (hit.node.kind === "dir") throw makeFsError("EISDIR", "copyfile", String(src));
		if ((mode & VFS_FS_CONSTANTS.COPYFILE_EXCL) !== 0 && this.existsSync(destNorm)) {
			throw makeFsError("EEXIST", "copyfile", String(dest));
		}
		this.writeFileSync(destNorm, (hit.node as InternalFileNode).data.slice());
	}

	cpSync(src: unknown, dest: unknown, opts?: { recursive?: boolean; force?: boolean; filter?: (s: string, d: string) => boolean }): void {
		const srcNorm = this.#normalizePath(src);
		const destNorm = this.#normalizePath(dest);
		const hit = this.#resolveNode(srcNorm, true);
		if (!hit) throw makeFsError("ENOENT", "cp", String(src));
		if (opts?.filter && !opts.filter(srcNorm, destNorm)) return;
		if (hit.node.kind === "dir") {
			if (!opts?.recursive) throw makeFsError("EISDIR", "cp", String(src));
			this.mkdirSync(destNorm, { recursive: true });
			for (const name of this.readdirSync(srcNorm) as string[]) {
				this.cpSync(`${srcNorm}/${name}`, `${destNorm}/${name}`, opts);
			}
			return;
		}
		const mode = opts?.force === false ? VFS_FS_CONSTANTS.COPYFILE_EXCL : 0;
		this.copyFileSync(srcNorm, destNorm, mode);
	}

	symlinkSync(_target: unknown, linkPath: unknown): void {
		throw makeFsError("ENOSYS", "symlink", String(linkPath), `ENOSYS: function not implemented, symlink '${linkPath}'`);
	}

	linkSync(_existingPath: unknown, newPath: unknown): void {
		throw makeFsError("ENOSYS", "link", String(newPath), `ENOSYS: function not implemented, link '${newPath}'`);
	}

	chmodSync(p: unknown, mode: number): void {
		const hit = this.#resolveNode(String(p), true);
		if (!hit) throw makeFsError("ENOENT", "chmod", String(p));
		hit.node.mode = mode & 0o7777;
		hit.node.ctimeMs = Date.now();
	}

	truncateSync(p: unknown, len = 0): void {
		const hit = this.#resolveNode(String(p), true, true);
		if (!hit) throw makeFsError("ENOENT", "truncate", String(p));
		if (hit.node.kind !== "file") throw makeFsError("EISDIR", "truncate", String(p));
		const next = new Uint8Array(Math.max(0, len));
		next.set(hit.node.data.subarray(0, next.byteLength), 0);
		hit.node.data = next;
		hit.node.contentLoaded = true;
		hit.node.reportedSize = next.byteLength;
		const now = Date.now();
		hit.node.mtimeMs = now;
		hit.node.ctimeMs = now;
		this.#enqueueWrite({
			type: "vfs.write",
			path: hit.normPath,
			contentBase64: bytesToBase64(next),
			byteLength: next.byteLength,
			mtimeMs: now,
		});
	}

	openSync(p: unknown, flags?: string | number, mode = 0o644): number {
		const norm = this.#normalizePath(p);
		const numFlags = parseOpenFlags(flags);
		const accMode = numFlags & 3;
		const readable = accMode === VFS_FS_CONSTANTS.O_RDONLY || accMode === VFS_FS_CONSTANTS.O_RDWR;
		const writable = accMode === VFS_FS_CONSTANTS.O_WRONLY || accMode === VFS_FS_CONSTANTS.O_RDWR;
		const create = (numFlags & VFS_FS_CONSTANTS.O_CREAT) !== 0;
		const excl = (numFlags & VFS_FS_CONSTANTS.O_EXCL) !== 0;
		const trunc = (numFlags & VFS_FS_CONSTANTS.O_TRUNC) !== 0;
		const append = (numFlags & VFS_FS_CONSTANTS.O_APPEND) !== 0;

		const hit = this.#resolveNode(norm, true, append && !trunc);
		if (hit && hit.node.kind === "dir") throw makeFsError("EISDIR", "open", String(p));
		if (hit && create && excl) throw makeFsError("EEXIST", "open", String(p));
		let fileNode: InternalFileNode;
		let resolvedPath = norm;
		if (!hit) {
			if (!create) throw makeFsError("ENOENT", "open", String(p));
			const parentHit = this.#resolveNode(parentDirOf(norm), true);
			if (!parentHit || parentHit.node.kind !== "dir") throw makeFsError("ENOENT", "open", String(p));
			const now = Date.now();
			fileNode = this.#putFileInMemory(norm, new Uint8Array(0), now, mode, false, true);
			this.#enqueueWrite({
				type: "vfs.write",
				path: norm,
				contentBase64: "",
				byteLength: 0,
				mtimeMs: now,
			});
		} else {
			resolvedPath = hit.normPath;
			fileNode = hit.node as InternalFileNode;
			if (trunc && writable) {
				const now = Date.now();
				fileNode.data = new Uint8Array(0);
				fileNode.contentLoaded = true;
				fileNode.reportedSize = 0;
				fileNode.mtimeMs = now;
				fileNode.ctimeMs = now;
				this.#enqueueWrite({
					type: "vfs.write",
					path: resolvedPath,
					contentBase64: "",
					byteLength: 0,
					mtimeMs: now,
				});
			}
		}

		const fd = this.#nextFd++;
		this.#fds.set(fd, {
			fd,
			path: resolvedPath,
			node: fileNode,
			flags: numFlags,
			position: append ? fileNode.data.byteLength : 0,
			appendOnly: append,
			readable,
			writable,
		});
		return fd;
	}

	readSync(fd: number, buffer: Uint8Array, offset = 0, length = buffer.byteLength - offset, position: number | null = null): number {
		if (!Number.isInteger(offset) || offset < 0 || offset > buffer.byteLength) {
			throw new RangeError(`The value of "offset" is out of range. It must be >= 0 and <= ${buffer.byteLength}. Received ${offset}`);
		}
		if (!Number.isInteger(length) || length < 0 || offset + length > buffer.byteLength) {
			throw new RangeError(`The value of "length" is out of range. It must be >= 0 and <= ${buffer.byteLength - offset}. Received ${length}`);
		}
		if (position !== null && position !== undefined && (typeof position !== "number" || !Number.isFinite(position) || position < 0)) {
			throw makeFsError("EINVAL", "read", String(fd), `EINVAL: invalid argument, read (position=${position})`);
		}
		const entry = this.#fds.get(fd);
		if (!entry || !entry.readable) throw makeFsError("EBADF", "read", String(fd));
		if (!entry.node.contentLoaded) {
			this.#layer2Query("read", entry.path);
			const refreshed = this.#nodes.get(entry.path);
			if (refreshed && refreshed.kind === "file") {
				entry.node = refreshed;
			}
			this.#assertContentLoaded(entry.node, "read", entry.path);
		}
		const pos = position !== null && position !== undefined ? position : entry.position;
		if (pos >= entry.node.data.byteLength || length <= 0) return 0;
		const available = Math.min(length, entry.node.data.byteLength - pos, buffer.byteLength - offset);
		if (available <= 0) return 0;
		buffer.set(entry.node.data.subarray(pos, pos + available), offset);
		if (position === null || position === undefined) {
			entry.position = pos + available;
		}
		return available;
	}

	writeSync(
		fd: number,
		bufferOrString: Uint8Array | string,
		offsetOrPosition?: number | null,
		lengthOrEncoding?: number | string | null,
		position?: number | null,
	): number {
		let bytes: Uint8Array;
		let writePos: number | null = null;
		if (typeof bufferOrString === "string") {
			const enc = typeof lengthOrEncoding === "string" ? lengthOrEncoding : "utf8";
			bytes = toUint8Array(bufferOrString, enc);
			writePos = typeof offsetOrPosition === "number" ? offsetOrPosition : null;
		} else {
			const off = offsetOrPosition ?? 0;
			const len = typeof lengthOrEncoding === "number" ? lengthOrEncoding : bufferOrString.byteLength - off;
			if (!Number.isInteger(off) || off < 0 || off > bufferOrString.byteLength) {
				throw new RangeError(`The value of "offset" is out of range. It must be >= 0 and <= ${bufferOrString.byteLength}. Received ${off}`);
			}
			if (!Number.isInteger(len) || len < 0 || off + len > bufferOrString.byteLength) {
				throw new RangeError(`The value of "length" is out of range. It must be >= 0 and <= ${bufferOrString.byteLength - off}. Received ${len}`);
			}
			bytes = bufferOrString.subarray(off, off + len);
			writePos = typeof position === "number" ? position : null;
		}
		if (writePos !== null && (!Number.isFinite(writePos) || writePos < 0)) {
			throw makeFsError("EINVAL", "write", String(fd), `EINVAL: invalid argument, write (position=${writePos})`);
		}

		if (fd === 1 || fd === 2) {
			return bytes.byteLength;
		}

		const entry = this.#fds.get(fd);
		if (!entry || !entry.writable) throw makeFsError("EBADF", "write", String(fd));
		this.#writeToFdEntry(entry, bytes, writePos, Date.now());
		return bytes.byteLength;
	}

	fstatSync(fd: number, opts?: { bigint?: boolean }): VfsStats | VfsBigIntStats {
		const entry = this.#fds.get(fd);
		if (!entry) throw makeFsError("EBADF", "fstat", String(fd));
		return opts?.bigint ? new VfsBigIntStats(entry.node) : new VfsStats(entry.node);
	}

	ftruncateSync(fd: number, len = 0): void {
		const entry = this.#fds.get(fd);
		if (!entry || !entry.writable) throw makeFsError("EBADF", "ftruncate", String(fd));
		const next = new Uint8Array(Math.max(0, len));
		next.set(entry.node.data.subarray(0, next.byteLength), 0);
		entry.node.data = next;
		entry.node.contentLoaded = true;
		entry.node.reportedSize = next.byteLength;
		const now = Date.now();
		entry.node.mtimeMs = now;
		entry.node.ctimeMs = now;
		if (entry.position > next.byteLength) entry.position = next.byteLength;
		this.#enqueueWrite({
			type: "vfs.write",
			path: entry.path,
			contentBase64: bytesToBase64(next),
			byteLength: next.byteLength,
			mtimeMs: now,
		});
	}

	fsyncSync(fd: number): void {
		const entry = this.#fds.get(fd);
		if (!entry) throw makeFsError("EBADF", "fsync", String(fd));
		void this.flushWrites();
	}

	closeSync(fd: number): void {
		if (!this.#fds.has(fd)) throw makeFsError("EBADF", "close", String(fd));
		this.#fds.delete(fd);
	}
}

export const vfsStore = new VfsStore();

export function hydrateVfs(payload: VfsHydratePayload): void {
	vfsStore.hydrate(payload);
}

export function applyExternalChange(path: string, entry: VfsExternalChangeEntry): void {
	vfsStore.applyExternalChange(path, entry);
}

export function flushVfsWrites(): Promise<void> {
	return vfsStore.flushWrites();
}

export function setVfsTransport(transport: VfsTransport | null): void {
	vfsStore.setTransport(transport);
}

export function setVfsBridgeConfig(config: { token?: string; baseUrl?: string }): void {
	vfsStore.setBridgeConfig(config);
}

export function getVfsBridgeConfig(): { token: string; baseUrl: string } {
	return vfsStore.getBridgeConfig();
}

export function setVfsRootAliases(aliases: { ompConfigRoot?: string; worktreeRoot?: string }): void {
	vfsStore.setRootAliases(aliases);
}

export function setVfsSyncFallback(fn: VfsSyncFallback | null): void {
	vfsStore.setSyncFallback(fn);
}

export function setVfsErrorHandler(fn: VfsErrorHandler | null): void {
	vfsStore.setErrorHandler(fn);
}

export function handleVfsResult(payload: Record<string, unknown>): void {
	vfsStore.handleVfsResult(payload);
}

export function resetVfsForTest(): void {
	vfsStore.reset();
}

export { textDecoder, textEncoder };
