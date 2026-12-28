export const sep = "/";
export const delimiter = ":";

function normalizeArray(parts: string[], allowAboveRoot: boolean): string[] {
	const res: string[] = [];
	for (const p of parts) {
		if (!p || p === ".") continue;
		if (p === "..") {
			if (res.length > 0 && res[res.length - 1] !== "..") res.pop();
			else if (allowAboveRoot) res.push("..");
		} else {
			res.push(p);
		}
	}
	return res;
}

export function isAbsolute(p: string): boolean {
	return p.startsWith("/");
}

export function normalize(p: string): string {
	const abs = isAbsolute(p);
	const trailing = p.endsWith("/");
	let out = normalizeArray(p.split("/"), !abs).join("/");
	if (!out && !abs) out = ".";
	if (out && trailing && !out.endsWith("/")) out += "/";
	return (abs ? "/" : "") + out;
}

export function join(...paths: string[]): string {
	const nonEmpty = paths.filter(Boolean);
	if (nonEmpty.length === 0) return ".";
	return normalize(nonEmpty.join("/"));
}

export function resolve(...paths: string[]): string {
	let resolved = "";
	let abs = false;
	for (let i = paths.length - 1; i >= 0 && !abs; i--) {
		const p = paths[i];
		if (!p) continue;
		resolved = p + "/" + resolved;
		abs = p.startsWith("/");
	}
	if (!abs) {
		resolved = "/workspace/" + resolved;
		abs = true;
	}
	resolved = normalizeArray(resolved.split("/"), !abs).join("/");
	return (abs ? "/" : "") + resolved || "/";
}

export function dirname(p: string): string {
	if (!p) return ".";
	let end = p.length;
	while (end > 1 && p.charCodeAt(end - 1) === 47) end--;
	const idx = p.lastIndexOf("/", end - 1);
	if (idx === -1) return ".";
	if (idx === 0) return "/";
	return p.slice(0, idx);
}

export function basename(p: string, ext?: string): string {
	let end = p.length;
	while (end > 1 && p.charCodeAt(end - 1) === 47) end--;
	const idx = p.lastIndexOf("/", end - 1);
	let base = p.slice(idx + 1, end);
	if (ext && base.endsWith(ext) && base.length > ext.length) {
		base = base.slice(0, base.length - ext.length);
	}
	return base;
}

export function extname(p: string): string {
	const base = basename(p);
	const idx = base.lastIndexOf(".");
	if (idx <= 0) return "";
	return base.slice(idx);
}

export function relative(from: string, to: string): string {
	const f = resolve(from).split("/").filter(Boolean);
	const t = resolve(to).split("/").filter(Boolean);
	let i = 0;
	while (i < f.length && i < t.length && f[i] === t[i]) i++;
	const up = new Array(f.length - i).fill("..");
	return [...up, ...t.slice(i)].join("/") || "";
}

export function parse(p: string) {
	const root = isAbsolute(p) ? "/" : "";
	const dir = dirname(p);
	const base = basename(p);
	const ext = extname(base);
	const name = ext ? base.slice(0, -ext.length) : base;
	return { root, dir, base, ext, name };
}

export const posix = {
	sep,
	delimiter,
	isAbsolute,
	normalize,
	join,
	resolve,
	dirname,
	basename,
	extname,
	relative,
	parse,
};

export const win32 = posix;

export default {
	sep,
	delimiter,
	isAbsolute,
	normalize,
	join,
	resolve,
	dirname,
	basename,
	extname,
	relative,
	parse,
	posix,
	win32,
};
