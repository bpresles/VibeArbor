// Lean stub for puppeteer-core (desktop browser automation is unavailable on iPadOS).
function unavailable(op: string): never {
	throw new Error(`puppeteer-core.${op} is disabled on iPadOS`);
}

export function launch(): Promise<never> { return Promise.reject(new Error("puppeteer-core is disabled on iPadOS")); }
export function connect(): Promise<never> { return Promise.reject(new Error("puppeteer-core is disabled on iPadOS")); }
export function createBrowserFetcher() { unavailable("createBrowserFetcher"); }
export const KnownDevices = {};
export class Browser {}
export class Page {}
export class HTTPRequest {}
export class HTTPResponse {}
export class ElementHandle {}
export class Frame {}

export default {
	launch,
	connect,
	createBrowserFetcher,
	KnownDevices,
	Browser,
	Page,
	HTTPRequest,
	HTTPResponse,
	ElementHandle,
	Frame,
};
