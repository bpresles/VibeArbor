// Minimal temporary stub for @oh-my-pi/pi-natives/vcs (full VCS bridge comes in M7.2).
function vcsUnavailable(operation: string): never {
	throw new Error(`VCS operation \`${operation}\` is unavailable in M7.1 (full bridge arrives in M7.2)`);
}

export function isVcsError(error: unknown): boolean {
	return error instanceof Error && error.name === "VcsError";
}
export function isEmptyCherryPick(error: unknown): boolean {
	return isVcsError(error) && (error as { code?: string }).code === "EmptyCherryPick";
}
export function git(): never { vcsUnavailable("git"); }
export function repo(): null { return null; }
export function repoForDisplay(): null { return null; }
export function require(): never { vcsUnavailable("require"); }
export function requireGit(): never { vcsUnavailable("requireGit"); }
export function gitInfo(): null { return null; }
export function jj(): null { return null; }
export function isPureJj(): boolean { return false; }
export function clone(): never { vcsUnavailable("clone"); }
export function detachGitDir(): never { vcsUnavailable("detachGitDir"); }
export async function copyGitObjects(): Promise<never> { vcsUnavailable("copyGitObjects"); }
export async function runPostCheckoutHook(): Promise<never> { vcsUnavailable("runPostCheckoutHook"); }
export function joinPatches(): never { vcsUnavailable("joinPatches"); }
export function validateHunkSelections(): never { vcsUnavailable("validateHunkSelections"); }
