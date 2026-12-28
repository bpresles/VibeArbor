export const URL = globalThis.URL;
export const URLSearchParams = globalThis.URLSearchParams;

export function pathToFileURL(filePath: string): URL {
	let resolved = String(filePath || "/");
	if (!resolved.startsWith("/")) resolved = `/workspace/${resolved}`;
	const encoded = resolved
		.split("/")
		.map(seg => encodeURIComponent(seg))
		.join("/");
	return new globalThis.URL(`file://${encoded}`);
}

export function fileURLToPath(urlOrString: string | URL): string {
	const u = urlOrString instanceof globalThis.URL ? urlOrString : new globalThis.URL(String(urlOrString));
	if (u.protocol !== "file:") {
		throw new TypeError(`The URL must be of scheme file: ${u.protocol}`);
	}
	return decodeURIComponent(u.pathname);
}

export function format(urlObject: string | URL): string {
	return String(urlObject);
}

export function parse(urlStr: string): URL {
	return new globalThis.URL(urlStr);
}

export function resolve(from: string, to: string): string {
	return new globalThis.URL(to, from).toString();
}

export default {
	URL,
	URLSearchParams,
	pathToFileURL,
	fileURLToPath,
	format,
	parse,
	resolve,
};
