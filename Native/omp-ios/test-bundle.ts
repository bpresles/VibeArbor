import * as assert from "node:assert/strict";
import * as path from "node:path";

const REPO_ROOT = path.resolve(import.meta.dir, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/OmpRuntime");
const BUNDLE_PATH = path.join(OUT_DIR, "omp-ios.bundle.js");
const WASM_PATH = path.join(OUT_DIR, "pi_natives.wasm32-wasip1.wasm");

// 1. Confirm static artifacts exist.
const bundleFile = Bun.file(BUNDLE_PATH);
const wasmFile = Bun.file(WASM_PATH);
assert.ok(await bundleFile.exists(), `Missing bundle at ${BUNDLE_PATH}`);
assert.ok(await wasmFile.exists(), `Missing wasm at ${WASM_PATH}`);
const wasmBytes = new Uint8Array(await wasmFile.arrayBuffer());
assert.ok(wasmBytes.byteLength > 100_000, `Unexpected tiny wasm: ${wasmBytes.byteLength}`);
console.log(`[1/4] Artifacts OK (bundle=${(bundleFile.size / 1024).toFixed(1)} KiB, wasm=${(wasmBytes.byteLength / 1024 / 1024).toFixed(2)} MiB)`);

// 2. Load the compiled runtime bundle in a headless mocked browser env (no global window auto-init).
const events: Array<Record<string, unknown>> = [];
let tuiANSI = "";
let tuiExited = false;

const mod = await import(BUNDLE_PATH);
const { OmpAgentRuntime } = mod;
assert.equal(typeof OmpAgentRuntime, "function", "Expected OmpAgentRuntime export from omp-ios.bundle.js");

const runtime = new OmpAgentRuntime({
	dark: true,
	columns: 80,
	rows: 24,
	transport: (msg: Record<string, unknown>) => {
		events.push(msg);
		if (msg.type === "tui.output") tuiANSI += String(msg.data ?? "");
		if (msg.type === "tui.exit") tuiExited = true;
		if (msg.type === "llm.streamStart") {
			const streamId = String(msg.streamId);
			const msgs = (msg.messages as Array<{ role: string }>) ?? [];
			const hasToolResult = msgs.some(m => m.role === "tool");
			queueMicrotask(() => {
				if (!hasToolResult) {
					runtime.bridge.receive({
						type: "llm.streamToolCall",
						streamId,
						toolCallId: "tc-smoke-1",
						name: "read",
						argumentsJSON: JSON.stringify({ path: "README.md" }),
					});
					runtime.bridge.receive({ type: "llm.streamDone", streamId });
				} else {
					runtime.bridge.receive({ type: "llm.streamDelta", streamId, delta: "Hello from real oh-my-pi Agent!" });
					runtime.bridge.receive({ type: "llm.streamDone", streamId });
				}
			});
		}
		if (msg.type === "tool.execute") {
			const requestId = String(msg.requestId);
			queueMicrotask(() => {
				runtime.bridge.receive({
					type: "tool.result",
					requestId,
					ok: true,
					outputSummary: "# Mock README",
					isError: false,
				});
			});
		}
	},
});

const status = await runtime.init(wasmBytes);
assert.equal(status.ompVersion, "19.8.15");
assert.equal(status.wasmLoaded, true, `WASM failed to load: ${status.wasmError}`);
console.log(`[2/4] WASM loaded OK (version=${status.wasmVersion})`);

// 3. Smoke-check real pi_natives.wasm + TermBackend/SwiftTermDriver ANSI output.
const smoke = await runtime.smokeCheck();
assert.equal(smoke.wasmTarget, "wasm32-wasip1");
assert.ok((smoke.visibleWidth as number) > 0, "visibleWidth should be > 0");
assert.equal(smoke.highlightHasANSI, true, "highlightCode should emit ANSI");
assert.ok((smoke.diffCount as number) > 0, "diffWords should return diff entries");
assert.equal(smoke.tuiHasANSI, true, "TermBackend should emit ANSI");
assert.equal(smoke.tuiContainsBrand, true, "TUI frame should contain oh-my-pi");
console.log(`[3/4] pi_natives.wasm & TermBackend smoke OK (width=${smoke.visibleWidth}, hlLen=${smoke.highlightLength}, diff=${smoke.diffCount}, tuiBytes=${smoke.tuiOutputBytes})`);

// 4. Full upstream Agent prompt + tool-call + streamed response + live TUI /help + Ctrl+D exit.
await runtime.startTUI({ columns: 80, rows: 24, dark: true, modelId: "mock/model", worktreeRoot: "/workspace/demo" });
await runtime.sendPrompt({ prompt: "Read README", providerId: "mock", modelId: "mock/model", worktreeRoot: "/workspace/demo" });
assert.ok(events.some(e => e.type === "agent.event" && e.eventType === "tool_start"), "Expected tool_start event");
assert.ok(events.some(e => e.type === "agent.event" && e.eventType === "tool_end"), "Expected tool_end event");
assert.ok(events.some(e => e.type === "agent.event" && e.eventType === "text_delta" && String(e.text).includes("Hello from real oh-my-pi")), "Expected streamed assistant text");

runtime.setWorkspaceFiles(["README.md", "src/index.ts", "src/app.ts"]);
runtime.sendTUIInput("/he\t\r");
await new Promise(r => setTimeout(r, 40));
assert.ok(tuiANSI.includes("Commands:"), "Expected Tab-completed /help command to display help");
runtime.sendTUIInput("@src/i\t");
await new Promise(r => setTimeout(r, 20));
assert.equal(runtime.tui.draft(), "@src/index.ts", "Expected @file Tab completion in TUI editor");
runtime.sendTUIInput("\x15"); // Ctrl+U clear line

// Verify uppercase Shift+S / Shift+A / Shift+D permission shortcuts.
const permDecisions: string[] = [];
for (const [key, expected] of [["S", "allowSession"], ["A", "allowOnce"], ["D", "deny"]] as const) {
	events.length = 0;
	runtime.setPermissionState("bash: confirm");
	runtime.sendTUIInput(key);
	await new Promise(r => setTimeout(r, 20));
	const reply = events.find(e => e.type === "tui.permission");
	assert.equal(reply?.decision, expected, `Expected uppercase '${key}' to emit '${expected}', got ${JSON.stringify(reply)}`);
	assert.equal(runtime.tui.permissionText(), null, `Expected permissionText cleared after '${key}'`);
	permDecisions.push(String(reply?.decision));
}

runtime.sendTUIInput("\x04"); // Ctrl+D
await new Promise(r => setTimeout(r, 40));
assert.equal(tuiExited, true, "Expected Ctrl+D to exit TUI");
assert.ok(tuiANSI.includes("oh-my-pi"), "Expected TUI output to include oh-my-pi");
console.log(`[4/4] Agent tool loop + TUI /he<Tab> + @file<Tab> + Shift+S/A/D (${permDecisions.join(",")}) + Ctrl+D exit OK (ansiBytes=${tuiANSI.length})`);
console.log("OMP_IOS_BUNDLE_TEST_PASS");
