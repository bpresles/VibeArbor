// Lean stub for axe-core (desktop browser accessibility testing is unavailable on iPadOS).
export const source = "";
export function run(): Promise<never> {
	return Promise.reject(new Error("axe-core is disabled on iPadOS"));
}
export function configure(): void {}
export function reset(): void {}
export default { source, run, configure, reset };
