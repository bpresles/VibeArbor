// Lean stub for desktop-only ui/apps/* (autoresearch, git, live-visualizer, log-viewer, protocol-probe, ps-top, raw-sse, shell-visualizer).
import type { UiEvent } from "@oh-my-pi/pi-tui";
import type { ShellVizLayer, ShellVizPreferences, ShellVizView } from "@oh-my-pi/pi-wire";

export const SHELL_VIZ_VIEWS: readonly ShellVizView[] = ["raw", "pseudo"];
export const SHELL_VIZ_LAYERS: readonly ShellVizLayer[] = ["color", "inline", "idioms", "effects", "unwrap"];

export interface ShellInspectorSource {
	presentation(): unknown;
	preferences(): ShellVizPreferences | undefined;
	replayEpoch(): number;
	liveOrigin(): boolean;
	action(value: string): void;
	close(): void;
}

export function shellVizEventAction(event: UiEvent, preferences: ShellVizPreferences): string | undefined {
	if (event.type === "action") return event.act === "shell-viz" ? event.value : undefined;
	if (event.type === "select") return event.item.startsWith("select:") ? event.item : `select:${event.item}`;
	if (event.type !== "change" || !("item" in event)) return undefined;
	const { item, value } = event;
	if (typeof value === "string" && value.includes(":")) return value;
	if (item === "shell-viz" && typeof value === "string") return value;
	if (item === "split" && typeof value === "boolean") return value === preferences.split ? undefined : "split";
	const layer = SHELL_VIZ_LAYERS.find(name => item === name || item === `layer:${name}`);
	if (layer && typeof value === "boolean") return value === preferences.layers[layer] ? undefined : `layer:${layer}`;
	if (item.startsWith("view:") && value === true) return item;
	if (item === "cursor" || item === "seek") return `seek:${String(value)}`;
	return `${item}:${String(value)}`;
}

export function applyShellVizAction(
	preferences: ShellVizPreferences,
	action: string,
	length: number,
): ShellVizPreferences {
	const next: ShellVizPreferences = {
		...preferences,
		layers: { ...preferences.layers },
		expandedNodes: [...preferences.expandedNodes],
	};
	const separator = action.indexOf(":");
	const verb = separator < 0 ? action : action.slice(0, separator);
	const arg = separator < 0 ? "" : action.slice(separator + 1);
	switch (verb) {
		case "view": {
			const view = SHELL_VIZ_VIEWS.find(name => name === arg);
			if (view) next.view = view;
			return next;
		}
		case "layer": {
			const layer = SHELL_VIZ_LAYERS.find(name => name === arg);
			if (layer) next.layers[layer] = !next.layers[layer];
			return next;
		}
		case "split":
			next.split = !next.split;
			return next;
		case "play":
			next.playing = length > 0;
			if (next.cursor === undefined || next.cursor >= length) next.cursor = 0;
			return next;
		case "pause":
			next.playing = false;
			return next;
		case "step":
			next.playing = false;
			next.cursor = Math.min(length, (next.cursor ?? length) + 1);
			return next;
		case "reset":
			next.playing = false;
			next.cursor = 0;
			return next;
		case "live":
			next.playing = false;
			delete next.cursor;
			return next;
		default:
			return preferences;
	}
}

export async function presentShellInspector(): Promise<void> {}
export async function presentRawSseViewer(): Promise<void> {}

export function meterValue(): number { return 0; }
export function voiceEnergy(): number { return 0; }
export function createLiveCallModel(): Record<string, unknown> { return {}; }
export const LiveVisualizer = () => null;
export const LiveDevicePicker = () => null;
export const LiveModelPicker = () => null;
export type LiveCallModel = Record<string, unknown>;
export type LiveCallDevices = Record<string, unknown>;
export type LiveCardTerm = Record<string, unknown>;
export type LivePhase = "connecting" | "listening" | "speaking" | "muted" | "error";
export const PHASE_COLORS: Record<string, string> = {};
export const PHASE_ICONS: Record<string, string> = {};

export const LogViewer = () => null;
export class LogViewerModel {}
export const ProtocolProbe = () => null;
export const PsTop = () => null;
export class PsTopModel {}
export type PsStatusTone = string;
export type PsTopModelType = Record<string, unknown>;

export const GitApp = () => null;
export class GitAppModel {}
export const GitHelp = () => null;
export function gitHelpSheet(): null { return null; }
export const SUMMARY_LIMIT = 50;
export const MINIMAP_COLUMNS = 0;
export function gitLayout(): Record<string, unknown> { return {}; }
export function visualKind(): string { return "text"; }
export type ChromeHit = Record<string, unknown>;
export type GitFocus = "diff" | "sidebar";
export type ViewMode = "inline" | "split";
export type DiffPaneModel = Record<string, unknown>;
export type HeaderHit = Record<string, unknown>;
export type Visual = Record<string, unknown>;
export type VisualKind = string;
export type WrapSpan = Record<string, unknown>;
export type DiffRow = Record<string, unknown>;
export type GitShortcutGroup = Record<string, unknown>;
export type SidebarLayout = Record<string, unknown>;
export type SidebarModel = Record<string, unknown>;
export type SidebarRow = Record<string, unknown>;
export type FileEntry = Record<string, unknown>;

export function shouldShowDashboard(): boolean { return false; }
export type AutoresearchDashboardRuntime = Record<string, unknown>;
export function findBestResult(): undefined { return undefined; }
export function modeStatus(): string { return ""; }
export function secondaryCell(): string { return ""; }
export function segmentSummary(): string { return ""; }
export function statusCounts(): Record<string, number> { return {}; }

export const CleansePanel = () => null;
export class CleanseRun {}
export const CleanseLive = () => null;
export const CleanseLogLine = () => null;
