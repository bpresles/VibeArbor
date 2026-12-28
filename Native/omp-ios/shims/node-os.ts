export const EOL = "\n";
export const devNull = "/dev/null";
export function platform(): string { return "ios"; }
export function arch(): string { return "arm64"; }
export function homedir(): string { return "/workspace"; }
export function tmpdir(): string { return "/tmp"; }
export function hostname(): string { return "vibearbor-ipad"; }
export function cpus(): unknown[] { return []; }
export function endianness(): string { return "LE"; }
export function totalmem(): number { return 8 * 1024 * 1024 * 1024; }
export function freemem(): number { return 2 * 1024 * 1024 * 1024; }
export function userInfo() { return { username: "developer", homedir: "/workspace", shell: "/bin/va-sh", uid: 501, gid: 20 }; }
export function release(): string { return "26.0"; }
export function type(): string { return "Darwin"; }
export const constants = { signals: { SIGINT: 2, SIGTERM: 15, SIGKILL: 9, SIGSTOP: 17, SIGCONT: 19, SIGHUP: 1 }, errno: {} };
export default { EOL, devNull, platform, arch, homedir, tmpdir, hostname, cpus, endianness, totalmem, freemem, userInfo, release, type, constants };
