/**
 * Lightweight headless host API stub for `extensibility/host-api.ts` in OmpRuntime-M7.
 * Avoids pulling `coding-agent/src/index.ts` -> `main.ts` -> `cli.ts` -> `modes/interactive-mode.ts` -> `ui/*`.
 */
import { VERSION } from "@oh-my-pi/pi-utils";
import { ModelRegistry } from "../../../vendor/oh-my-pi/packages/coding-agent/src/config/model-registry";
import { Settings, settings } from "../../../vendor/oh-my-pi/packages/coding-agent/src/config/settings";
import { loadSkills } from "../../../vendor/oh-my-pi/packages/coding-agent/src/extensibility/skills";
import { AgentSession } from "../../../vendor/oh-my-pi/packages/coding-agent/src/session/agent-session";
import { SessionManager } from "../../../vendor/oh-my-pi/packages/coding-agent/src/session/session-manager";

const api = {
	VERSION,
	Settings,
	settings,
	SessionManager,
	AgentSession,
	ModelRegistry,
	loadSkills,
};

export function getCodingAgentApi() {
	return api;
}
