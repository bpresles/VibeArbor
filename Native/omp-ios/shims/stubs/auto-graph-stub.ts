// Lean no-op stub for desktop-only auto-graph table charting (`coding-agent/src/auto-graph/*`).
export interface TableAnalysis {
	[key: string]: unknown;
}

export interface ChartPlan {
	[key: string]: unknown;
}

export function analyzeTable(): TableAnalysis | null {
	return null;
}

export function worthCharting(): boolean {
	return false;
}

export function shouldJudge(): boolean {
	return false;
}

export function planChart(): ChartPlan | undefined {
	return undefined;
}

export function buildChart(): unknown {
	return undefined;
}

export function renderChartSvg(): string {
	return "";
}

export async function pickTableChart(): Promise<ChartPlan | null> {
	return null;
}
