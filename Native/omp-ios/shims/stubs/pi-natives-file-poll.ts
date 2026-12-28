// Minimal M7.1 stub for @oh-my-pi/pi-natives/file-poll (VFS handles in-memory updates directly).
export function pollFile(_path?: string, _cb?: () => void, _intervalMs?: number): () => void {
	return () => {};
}
export default { pollFile };
