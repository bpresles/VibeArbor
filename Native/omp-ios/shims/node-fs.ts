function enoent(path: unknown): Error & { code: string } {
	const err = new Error(`ENOENT: no such file or directory '${String(path)}'`) as Error & { code: string };
	err.code = "ENOENT";
	return err;
}

export const constants = { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1, O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 64, O_TRUNC: 512, O_APPEND: 1024, O_EXCL: 128 };
export function existsSync(): boolean { return false; }
export function readFileSync(p: unknown): never { throw enoent(p); }
export function writeFileSync(): void {}
export function mkdirSync(): void {}
export function readdirSync(): string[] { return []; }
export function statSync(p: unknown): never { throw enoent(p); }
export function lstatSync(p: unknown): never { throw enoent(p); }
export function fstatSync(p: unknown): never { throw enoent(p); }
export function readlinkSync(p: unknown): never { throw enoent(p); }
export function mkdtempSync(prefix: string): string { return `${prefix}ios`; }
export function unlinkSync(): void {}
export function rmSync(): void {}
export function renameSync(): void {}
export function appendFileSync(): void {}
export function copyFileSync(): void {}
export function realpathSync(p: string): string { return p; }
export function accessSync(p: unknown): never { throw enoent(p); }
export function openSync(p: unknown): never { throw enoent(p); }
export function closeSync(): void {}
export function writeSync(): number { return 0; }
export function readSync(): number { return 0; }
export function cpSync(): void {}
export function chmodSync(): void {}
export function watch() { return { close() {}, unref() {} }; }
export function watchFile(): void {}
export function unwatchFile(): void {}
export function createReadStream() { throw enoent("stream"); }
export function createWriteStream() { return { write() { return true; }, end() {}, on() { return this; }, destroy() {} }; }

export const promises = {
	readFile: async (p: unknown) => { throw enoent(p); },
	writeFile: async () => {},
	mkdir: async () => undefined,
	readdir: async () => [] as string[],
	stat: async (p: unknown) => { throw enoent(p); },
	lstat: async (p: unknown) => { throw enoent(p); },
	access: async (p: unknown) => { throw enoent(p); },
	unlink: async () => {},
	rm: async () => {},
	rename: async () => {},
	appendFile: async () => {},
	copyFile: async () => {},
	realpath: async (p: string) => p,
	mkdtemp: async (prefix: string) => `${prefix}ios`,
	chmod: async () => {},
	open: async (p: unknown) => { throw enoent(p); },
};

export default {
	constants,
	existsSync,
	readFileSync,
	writeFileSync,
	mkdirSync,
	readdirSync,
	statSync,
	lstatSync,
	fstatSync,
	readlinkSync,
	mkdtempSync,
	unlinkSync,
	rmSync,
	renameSync,
	appendFileSync,
	copyFileSync,
	realpathSync,
	accessSync,
	openSync,
	closeSync,
	writeSync,
	readSync,
	cpSync,
	chmodSync,
	watch,
	watchFile,
	unwatchFile,
	createReadStream,
	createWriteStream,
	promises,
};
