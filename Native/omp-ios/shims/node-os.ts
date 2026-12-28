export const EOL = "\n";
export const devNull = "/dev/null";
export function platform(): string { return "ios"; }
export function arch(): string { return "arm64"; }
export function homedir(): string { return "/workspace"; }
export function tmpdir(): string { return "/tmp"; }
export function hostname(): string { return "vibearbor-ipad"; }
export function cpus(): unknown[] { return []; }
export function availableParallelism(): number { return 2; }
export function endianness(): string { return "LE"; }
export function totalmem(): number { return 8 * 1024 * 1024 * 1024; }
export function freemem(): number { return 2 * 1024 * 1024 * 1024; }
export function loadavg(): number[] { return [0, 0, 0]; }
export function uptime(): number { return 0; }
export function networkInterfaces(): Record<string, unknown[]> { return {}; }
export function userInfo() { return { username: "developer", homedir: "/workspace", shell: "/bin/va-sh", uid: 501, gid: 20 }; }
export function release(): string { return "26.0"; }
export function version(): string { return "Darwin Kernel"; }
export function machine(): string { return "arm64"; }
export function type(): string { return "Darwin"; }
export function setPriority(): void {}
export const constants = {
	signals: { SIGINT: 2, SIGTERM: 15, SIGKILL: 9, SIGSTOP: 17, SIGCONT: 19, SIGHUP: 1 },
	errno: {},
	priority: { PRIORITY_LOW: 19, PRIORITY_BELOW_NORMAL: 10, PRIORITY_NORMAL: 0, PRIORITY_ABOVE_NORMAL: -7, PRIORITY_HIGH: -14, PRIORITY_HIGHEST: -20 },
};
export default {
	EOL,
	devNull,
	platform,
	arch,
	homedir,
	tmpdir,
	hostname,
	cpus,
	availableParallelism,
	endianness,
	totalmem,
	freemem,
	loadavg,
	uptime,
	networkInterfaces,
	userInfo,
	release,
	version,
	machine,
	type,
	setPriority,
	constants,
};
