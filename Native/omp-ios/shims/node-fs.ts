import { vfsStore, VFS_FS_CONSTANTS, VfsBigIntStats, VfsDirent, VfsStats } from "../src/vfs-store";
import { Buffer } from "./node-buffer";

export const constants = VFS_FS_CONSTANTS;
export const Stats = VfsStats;
export const BigIntStats = VfsBigIntStats;
export const Dirent = VfsDirent;

export type { VfsStats, VfsBigIntStats, VfsDirent };

export function existsSync(p: unknown): boolean {
	return vfsStore.existsSync(p);
}

export function readFileSync(pOrFd: unknown, options?: string | { encoding?: string | null }): Buffer | string {
	return vfsStore.readFileSync(pOrFd, options);
}

export function writeFileSync(
	pOrFd: unknown,
	data: string | ArrayBufferView | ArrayBuffer,
	options?: string | { encoding?: string | null; mode?: number },
): void {
	vfsStore.writeFileSync(pOrFd, data, options);
}

export function appendFileSync(
	pOrFd: unknown,
	data: string | ArrayBufferView | ArrayBuffer,
	options?: string | { encoding?: string | null; mode?: number },
): void {
	vfsStore.appendFileSync(pOrFd, data, options);
}

export function mkdirSync(p: unknown, options?: number | { recursive?: boolean; mode?: number }): string | undefined {
	return vfsStore.mkdirSync(p, options);
}

export function readdirSync(
	p: unknown,
	options?: string | { withFileTypes?: boolean; recursive?: boolean },
): Array<string | VfsDirent> {
	return vfsStore.readdirSync(p, options);
}

export function statSync(p: unknown, opts?: { bigint?: boolean; throwIfNoEntry?: boolean }): VfsStats | VfsBigIntStats | undefined {
	return vfsStore.statSync(p, opts);
}

export function lstatSync(p: unknown, opts?: { bigint?: boolean; throwIfNoEntry?: boolean }): VfsStats | VfsBigIntStats | undefined {
	return vfsStore.lstatSync(p, opts);
}

export function fstatSync(fd: number, opts?: { bigint?: boolean }): VfsStats | VfsBigIntStats {
	return vfsStore.fstatSync(fd, opts);
}

export function readlinkSync(p: unknown): string {
	return vfsStore.readlinkSync(p);
}

export function symlinkSync(target: unknown, linkPath: unknown): void {
	vfsStore.symlinkSync(target, linkPath);
}

export function linkSync(existingPath: unknown, newPath: unknown): void {
	vfsStore.linkSync(existingPath, newPath);
}

export function mkdtempSync(prefix: string): string {
	return vfsStore.mkdtempSync(prefix);
}

export function unlinkSync(p: unknown): void {
	vfsStore.unlinkSync(p);
}

export function rmdirSync(p: unknown, opts?: { recursive?: boolean }): void {
	vfsStore.rmdirSync(p, opts);
}

export function rmSync(p: unknown, options?: { recursive?: boolean; force?: boolean }): void {
	vfsStore.rmSync(p, options);
}

export function renameSync(oldPath: unknown, newPath: unknown): void {
	vfsStore.renameSync(oldPath, newPath);
}

export function copyFileSync(src: unknown, dest: unknown, mode = 0): void {
	vfsStore.copyFileSync(src, dest, mode);
}

export function cpSync(
	src: unknown,
	dest: unknown,
	opts?: { recursive?: boolean; force?: boolean; filter?: (s: string, d: string) => boolean },
): void {
	vfsStore.cpSync(src, dest, opts);
}

export function chmodSync(p: unknown, mode: number): void {
	vfsStore.chmodSync(p, mode);
}

export function fchmodSync(_fd: number, _mode: number): void {}

export function truncateSync(p: unknown, len = 0): void {
	vfsStore.truncateSync(p, len);
}

export function ftruncateSync(fd: number, len = 0): void {
	vfsStore.ftruncateSync(fd, len);
}

export function fsyncSync(fd: number): void {
	vfsStore.fsyncSync(fd);
}

export const realpathSync = Object.assign(
	function realpathSync(p: unknown): string {
		return vfsStore.realpathSync(p);
	},
	{
		native(p: unknown): string {
			return vfsStore.realpathSync(p);
		},
	},
);

export function accessSync(p: unknown): void {
	vfsStore.accessSync(p);
}

export function openSync(p: unknown, flags?: string | number, mode = 0o644): number {
	return vfsStore.openSync(p, flags, mode);
}

export function closeSync(fd: number): void {
	vfsStore.closeSync(fd);
}

export function writeSync(
	fd: number,
	bufferOrString: Uint8Array | string,
	offsetOrPosition?: number | null,
	lengthOrEncoding?: number | string | null,
	position?: number | null,
): number {
	return vfsStore.writeSync(fd, bufferOrString, offsetOrPosition, lengthOrEncoding, position);
}

export function write(
	fd: number,
	bufferOrString: Uint8Array | string,
	offsetOrPosOrCb?: number | null | ((err: Error | null, written: number, buf: any) => void),
	lengthOrEncOrCb?: number | string | null | ((err: Error | null, written: number, buf: any) => void),
	posOrCb?: number | null | ((err: Error | null, written: number, buf: any) => void),
	cb?: (err: Error | null, written: number, buf: any) => void,
): void {
	const args = [offsetOrPosOrCb, lengthOrEncOrCb, posOrCb, cb];
	const callback = args.find(a => typeof a === "function") as ((err: Error | null, written: number, buf: any) => void) | undefined;
	const off = typeof offsetOrPosOrCb === "number" ? offsetOrPosOrCb : undefined;
	const len = typeof lengthOrEncOrCb === "number" || typeof lengthOrEncOrCb === "string" ? lengthOrEncOrCb : undefined;
	const pos = typeof posOrCb === "number" ? posOrCb : undefined;
	try {
		const written = vfsStore.writeSync(fd, bufferOrString, off, len, pos);
		queueMicrotask(() => callback?.(null, written, bufferOrString));
	} catch (err) {
		queueMicrotask(() => callback?.(err as Error, 0, bufferOrString));
	}
}

export function readSync(
	fd: number,
	buffer: Uint8Array,
	offset = 0,
	length = buffer.byteLength - offset,
	position: number | null = null,
): number {
	return vfsStore.readSync(fd, buffer, offset, length, position);
}

export function statfsSync(): Record<string, number> {
	return {
		type: 0,
		bsize: 4096,
		blocks: 1_048_576,
		bfree: 524_288,
		bavail: 524_288,
		files: 100_000,
		ffree: 50_000,
	};
}

export function utimesSync(): void {}

export function watch() {
	return {
		close() {},
		unref() {},
		ref() {},
		on() { return this; },
		off() { return this; },
	};
}

export function watchFile(): void {}
export function unwatchFile(): void {}

export function createReadStream(p: unknown) {
	const listeners = new Map<string, Array<(...args: unknown[]) => void>>();
	const emit = (ev: string, ...args: unknown[]) => {
		for (const fn of listeners.get(ev) ?? []) fn(...args);
	};
	const stream = {
		on(ev: string, fn: (...args: unknown[]) => void) {
			const list = listeners.get(ev) ?? [];
			list.push(fn);
			listeners.set(ev, list);
			return stream;
		},
		once(ev: string, fn: (...args: unknown[]) => void) {
			const wrapped = (...args: unknown[]) => {
				stream.off(ev, wrapped);
				fn(...args);
			};
			return stream.on(ev, wrapped);
		},
		off(ev: string, fn: (...args: unknown[]) => void) {
			listeners.set(ev, (listeners.get(ev) ?? []).filter(f => f !== fn));
			return stream;
		},
		destroy() {},
		close() {},
		pipe(dest: any) { return dest; },
	};
	queueMicrotask(() => {
		try {
			const data = vfsStore.readFileSync(p) as Buffer;
			emit("data", data);
			emit("end");
			emit("close");
		} catch (err) {
			emit("error", err);
		}
	});
	return stream;
}

export function createWriteStream(p: unknown) {
	const chunks: Uint8Array[] = [];
	const listeners = new Map<string, Array<(...args: unknown[]) => void>>();
	const emit = (ev: string, ...args: unknown[]) => {
		for (const fn of listeners.get(ev) ?? []) fn(...args);
	};
	const stream = {
		write(chunk: string | Uint8Array) {
			chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
			return true;
		},
		end(chunk?: string | Uint8Array, cb?: () => void) {
			if (chunk !== undefined) stream.write(chunk);
			try {
				vfsStore.writeFileSync(p, Buffer.concat(chunks));
				emit("finish");
				emit("close");
				cb?.();
			} catch (err) {
				emit("error", err);
			}
		},
		on(ev: string, fn: (...args: unknown[]) => void) {
			const list = listeners.get(ev) ?? [];
			list.push(fn);
			listeners.set(ev, list);
			return stream;
		},
		destroy() {},
	};
	return stream;
}

export class VfsFileHandle {
	readonly fd: number;
	#closed = false;

	constructor(fd: number) {
		this.fd = fd;
	}

	async stat(opts?: { bigint?: boolean }): Promise<VfsStats | VfsBigIntStats> {
		return vfsStore.fstatSync(this.fd, opts);
	}

	async read(buffer: Uint8Array, offset = 0, length = buffer.byteLength - offset, position: number | null = null) {
		await vfsStore.ensureFdLoadedAsync(this.fd);
		const bytesRead = vfsStore.readSync(this.fd, buffer, offset, length, position);
		return { bytesRead, buffer };
	}

	async write(
		bufferOrString: Uint8Array | string,
		offsetOrPosition?: number | null,
		lengthOrEncoding?: number | string | null,
		position?: number | null,
	) {
		const bytesWritten = vfsStore.writeSync(this.fd, bufferOrString, offsetOrPosition, lengthOrEncoding, position);
		return { bytesWritten, buffer: bufferOrString };
	}

	async readFile(options?: string | { encoding?: string | null }): Promise<Buffer | string> {
		await vfsStore.ensureFdLoadedAsync(this.fd);
		return vfsStore.readFileSync(this.fd, options);
	}

	async *readLines(options?: { encoding?: string | null }): AsyncIterableIterator<string> {
		const encoding = options?.encoding ?? "utf8";
		const text = String(await this.readFile({ encoding }));
		if (text.length === 0) return;
		const lines = text.split(/\r?\n/);
		if (text.endsWith("\n")) {
			lines.pop();
		}
		for (const line of lines) {
			yield line;
		}
	}

	async writeFile(data: string | ArrayBufferView | ArrayBuffer, options?: string | { encoding?: string | null; mode?: number }): Promise<void> {
		vfsStore.writeFileSync(this.fd, data, options);
	}

	async truncate(len = 0): Promise<void> {
		vfsStore.ftruncateSync(this.fd, len);
	}

	async sync(): Promise<void> {
		vfsStore.fsyncSync(this.fd);
	}

	async datasync(): Promise<void> {
		vfsStore.fsyncSync(this.fd);
	}

	async close(): Promise<void> {
		if (!this.#closed) {
			this.#closed = true;
			vfsStore.closeSync(this.fd);
		}
	}

	async [Symbol.asyncDispose](): Promise<void> {
		await this.close();
	}
}

export const promises = {
	constants,
	exists: async (p: unknown) => vfsStore.existsSync(p),
	readFile: async (p: unknown, options?: string | { encoding?: string | null }) => {
		if (typeof p === "number") {
			await vfsStore.ensureFdLoadedAsync(p);
		} else {
			await vfsStore.ensureFileLoadedAsync(p);
		}
		return vfsStore.readFileSync(p, options);
	},
	writeFile: async (
		p: unknown,
		data: string | ArrayBufferView | ArrayBuffer,
		options?: string | { encoding?: string | null; mode?: number },
	) => {
		vfsStore.writeFileSync(p, data, options);
	},
	appendFile: async (
		p: unknown,
		data: string | ArrayBufferView | ArrayBuffer,
		options?: string | { encoding?: string | null; mode?: number },
	) => {
		vfsStore.appendFileSync(p, data, options);
	},
	mkdir: async (p: unknown, options?: number | { recursive?: boolean; mode?: number }) => vfsStore.mkdirSync(p, options),
	mkdtemp: async (prefix: string) => vfsStore.mkdtempSync(prefix),
	readdir: async (p: unknown, options?: string | { withFileTypes?: boolean; recursive?: boolean }) => vfsStore.readdirSync(p, options),
	stat: async (p: unknown, opts?: { bigint?: boolean; throwIfNoEntry?: boolean }) => vfsStore.statSync(p, opts),
	lstat: async (p: unknown, opts?: { bigint?: boolean; throwIfNoEntry?: boolean }) => vfsStore.lstatSync(p, opts),
	access: async (p: unknown) => { vfsStore.accessSync(p); },
	unlink: async (p: unknown) => { vfsStore.unlinkSync(p); },
	rmdir: async (p: unknown, opts?: { recursive?: boolean }) => { vfsStore.rmdirSync(p, opts); },
	rm: async (p: unknown, options?: { recursive?: boolean; force?: boolean }) => { vfsStore.rmSync(p, options); },
	rename: async (oldPath: unknown, newPath: unknown) => { vfsStore.renameSync(oldPath, newPath); },
	copyFile: async (src: unknown, dest: unknown, mode = 0) => { vfsStore.copyFileSync(src, dest, mode); },
	cp: async (
		src: unknown,
		dest: unknown,
		opts?: { recursive?: boolean; force?: boolean; filter?: (s: string, d: string) => boolean },
	) => {
		vfsStore.cpSync(src, dest, opts);
	},
	realpath: async (p: unknown) => vfsStore.realpathSync(p),
	readlink: async (p: unknown) => vfsStore.readlinkSync(p),
	symlink: async (target: unknown, linkPath: unknown) => { vfsStore.symlinkSync(target, linkPath); },
	link: async (existingPath: unknown, newPath: unknown) => { vfsStore.linkSync(existingPath, newPath); },
	chmod: async (p: unknown, mode: number) => { vfsStore.chmodSync(p, mode); },
	truncate: async (p: unknown, len = 0) => { vfsStore.truncateSync(p, len); },
	utimes: async () => {},
	statfs: async () => statfsSync(),
	open: async (p: unknown, flags?: string | number, mode = 0o644) => new VfsFileHandle(vfsStore.openSync(p, flags, mode)),
	opendir: async (p: unknown) => {
		const entries = vfsStore.readdirSync(p, { withFileTypes: true }) as VfsDirent[];
		let idx = 0;
		return {
			path: String(p),
			async read(): Promise<VfsDirent | null> {
				return idx < entries.length ? entries[idx++]! : null;
			},
			async close(): Promise<void> {},
			async *[Symbol.asyncIterator]() {
				for (const e of entries) yield e;
			},
		};
	},
};

export default {
	constants,
	Stats,
	BigIntStats,
	Dirent,
	existsSync,
	readFileSync,
	writeFileSync,
	appendFileSync,
	mkdirSync,
	readdirSync,
	statSync,
	lstatSync,
	fstatSync,
	readlinkSync,
	symlinkSync,
	linkSync,
	mkdtempSync,
	unlinkSync,
	rmdirSync,
	rmSync,
	renameSync,
	copyFileSync,
	cpSync,
	chmodSync,
	fchmodSync,
	truncateSync,
	ftruncateSync,
	fsyncSync,
	realpathSync,
	accessSync,
	openSync,
	closeSync,
	write,
	writeSync,
	readSync,
	statfsSync,
	utimesSync,
	watch,
	watchFile,
	unwatchFile,
	createReadStream,
	createWriteStream,
	promises,
};
