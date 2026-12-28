/**
 * Lean `packages/catalog/src/compat/anthropic.ts` stub for OmpRuntime-M7.
 * Keeps official/Azure/Cloudflare Anthropic endpoint checks while disabling Bedrock/Vertex checks.
 */
import { $env, logger } from "@oh-my-pi/pi-utils";
import { hostMatchesUrl } from "./pi-catalog-hosts-stub";

const OFFICIAL_ANTHROPIC_URL = "https://api.anthropic.com";

export function isOfficialAnthropicApiUrl(baseUrl?: string): boolean {
	if (!baseUrl) return true;
	const lower = baseUrl.toLowerCase();
	return lower === OFFICIAL_ANTHROPIC_URL || lower.startsWith(`${OFFICIAL_ANTHROPIC_URL}/`);
}

export const ANTHROPIC_API_VERSIONS = ["2023-06-01", "2026-10-21"] as const;
export type AnthropicApiVersion = (typeof ANTHROPIC_API_VERSIONS)[number];
export const LEGACY_ANTHROPIC_API_VERSION: AnthropicApiVersion = "2023-06-01";

let warnedInvalidApiVersion: string | undefined;

function isAnthropicApiVersion(value: string): value is AnthropicApiVersion {
	return (ANTHROPIC_API_VERSIONS as readonly string[]).includes(value);
}

export function resolveAnthropicApiVersion(baseUrl?: string): AnthropicApiVersion {
	if (!isOfficialAnthropicApiUrl(baseUrl)) return LEGACY_ANTHROPIC_API_VERSION;
	const configured = $env.PI_ANTHROPIC_API_VERSION?.trim();
	if (!configured) return LEGACY_ANTHROPIC_API_VERSION;
	if (isAnthropicApiVersion(configured)) return configured;
	if (warnedInvalidApiVersion !== configured) {
		warnedInvalidApiVersion = configured;
		logger.warn("anthropic: unsupported PI_ANTHROPIC_API_VERSION; using legacy version", {
			configured,
			supported: ANTHROPIC_API_VERSIONS,
			using: LEGACY_ANTHROPIC_API_VERSION,
		});
	}
	return LEGACY_ANTHROPIC_API_VERSION;
}

export function anthropicApiVersionAcceptsSamplingParams(version: AnthropicApiVersion): boolean {
	return version === "2023-06-01";
}

const CLOUDFLARE_ANTHROPIC_GATEWAY_URL_MARKER = /gateway\.ai\.cloudflare\.com\/.+\/anthropic(?:\/|$)/i;
const AZURE_ANTHROPIC_URL_MARKER = /(?:^|\/\/|\.)[a-z0-9-]+\.(?:inference|services)\.ai\.azure\.com/i;

export function isBedrockAnthropicRoute(): boolean {
	return false;
}

export function isAzureAnthropicRoute(baseUrl?: string): boolean {
	return baseUrl !== undefined && AZURE_ANTHROPIC_URL_MARKER.test(baseUrl);
}

export function isAnthropicSigningProxyUrl(baseUrl?: string): boolean {
	return (
		hostMatchesUrl(baseUrl, "githubCopilot") ||
		hostMatchesUrl(baseUrl, "zenmux") ||
		(baseUrl !== undefined && CLOUDFLARE_ANTHROPIC_GATEWAY_URL_MARKER.test(baseUrl)) ||
		isAzureAnthropicRoute(baseUrl)
	);
}
