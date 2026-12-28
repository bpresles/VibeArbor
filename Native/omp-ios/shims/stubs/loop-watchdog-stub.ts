export interface LoopSampleFrame {
	name: string;
	url: string;
	line: number;
}

export interface LoopSample {
	atMs: number;
	frames: readonly LoopSampleFrame[];
}

export interface LoopSampler {
	start(): void;
	stop(): void;
	drain(): LoopSample[];
	discard(): void;
}

export interface LoopBlockSummary {
	cause: string;
	share: number;
	top: string[];
}

export interface LoopWatchdogOptions {
	intervalMs?: number;
	thresholdMs?: number;
	sleepMs?: number;
	now?: () => number;
	cpuNow?: () => number;
	schedule?: (cb: () => void, ms: number) => { unref?(): void; cancel?(): void };
	sampler?: LoopSampler | null;
}

/**
 * Lightweight no-op `LoopWatchdog` for iPadOS WKWebView:
 * avoids `process.cpuUsage()`, `bun:jsc` stack sampling, and the 250 ms timer.
 */
export class LoopWatchdog {
	constructor(_opts?: LoopWatchdogOptions) {}
	start(): void {}
	stop(): void {}
	isStalled(): boolean {
		return false;
	}
	lastStallEndedAt(): number {
		return Number.NEGATIVE_INFINITY;
	}
	getLastStall(): null {
		return null;
	}
}

export function createJscLoopSampler(): LoopSampler | null {
	return null;
}

export function summarizeBlock(_samples?: readonly LoopSample[], _blockedMs?: number): LoopBlockSummary | null {
	return null;
}

export function holdLoopSampling(): () => void {
	return () => {};
}
