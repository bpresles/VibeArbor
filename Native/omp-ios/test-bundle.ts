import * as assert from "node:assert/strict";
import * as path from "node:path";

const REPO_ROOT = path.resolve(import.meta.dir, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/OmpRuntime");
const BUNDLE_PATH = path.join(OUT_DIR, "omp-ios.bundle.js");
const INDEX_PATH = path.join(OUT_DIR, "index.html");
const WASM_PATH = path.join(OUT_DIR, "pi_natives.wasm32-wasip1.wasm");

const MAX_BUNDLE_BYTES = 12 * 1024 * 1024;
const stripAnsi = (s: string) =>
	s.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "").replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "");

// 1. Confirm static artifacts, index.html, and bundle size (< 12 MiB).
const bundleFile = Bun.file(BUNDLE_PATH);
const indexFile = Bun.file(INDEX_PATH);
const wasmFile = Bun.file(WASM_PATH);
assert.ok(await bundleFile.exists(), `Missing bundle at ${BUNDLE_PATH}`);
assert.ok(await indexFile.exists(), `Missing index.html at ${INDEX_PATH}`);
assert.ok(await wasmFile.exists(), `Missing wasm at ${WASM_PATH}`);
const indexHtml = await indexFile.text();
assert.ok(indexHtml.includes("omp-ios.bundle.js"), "index.html must reference omp-ios.bundle.js");
assert.ok(bundleFile.size < MAX_BUNDLE_BYTES, `Bundle exceeds 12 MiB: ${bundleFile.size} bytes`);
const wasmBytes = new Uint8Array(await wasmFile.arrayBuffer());
assert.ok(wasmBytes.byteLength > 100_000, `Unexpected tiny wasm: ${wasmBytes.byteLength}`);
console.log(
	`[1/5] Artifacts OK (bundle=${(bundleFile.size / 1024).toFixed(1)} KiB / ${(bundleFile.size / 1024 / 1024).toFixed(2)} MiB, wasm=${(wasmBytes.byteLength / 1024 / 1024).toFixed(2)} MiB)`,
);

const mod = await import(BUNDLE_PATH);
const {
	AgentSession,
	AgentStorage,
	AppFrame,
	BUILTIN_SLASH_COMMANDS,
	DIRECT_STREAM_DISABLED_MSG,
	EditStore,
	HistoryStorage,
	HostBridge,
	InteractiveMode,
	MCPManager,
	ModelRegistryShim,
	NATIVE_KEYCHAIN_SENTINEL,
	OmpAgentRuntime,
	PastelStatuslineController,
	STDIO_UNAVAILABLE_ERROR,
	SessionIndex,
	SessionManager,
	Settings,
	StatusLineHost,
	VfsFileHandle,
	applyExternalChange,
	bunJsonlShim,
	capToolOutput,
	cfgSessionWorktreeScope,
	complete,
	completeSimple,
	createInteractiveDriver,
	createMcpHostAccess,
	flushOmpStores,
	flushVfsWrites,
	getAgentDir,
	getDefaultHostBridge,
	getHostDefaultStreamFn,
	getSessionsDir,
	getVcsSnapshot,
	handleHostMessage,
	handleVfsResult,
	hydrateOmpKV,
	hydrateVfs,
	loadSkills,
	mcpHostAccess,
	modelRegistryShim,
	piAiBarrelShim,
	refreshVcsSnapshot,
	resetVcsForTest,
	resetVfsForTest,
	setAgentDir,
	setDefaultHostBridge,
	setHostDefaultStreamFn,
	setOmpStoreTransport,
	setVfsBridgeConfig,
	setVfsErrorHandler,
	setVfsRootAliases,
	setVfsSyncFallback,
	setVfsTransport,
	shellReservedCommandNames,
	statusLineHost,
	stream,
	streamSimple,
	vcsShim,
	vfsFsPromises,
	vfsNodeFs,
	vfsStore,
	warmHighlighter,
} = mod;

assert.equal(typeof warmHighlighter, "function", "Expected warmHighlighter export");
assert.equal(await warmHighlighter(), undefined, "warmHighlighter() must resolve to undefined without loading grammars");

assert.equal(typeof OmpAgentRuntime, "function", "Expected OmpAgentRuntime export");
assert.equal(typeof InteractiveMode, "function", "Expected InteractiveMode export");
assert.equal(typeof AppFrame, "function", "Expected AppFrame export");
assert.equal(typeof createInteractiveDriver, "function", "Expected createInteractiveDriver export");
assert.equal(typeof SessionManager, "function", "Expected SessionManager export");
assert.equal(typeof Settings, "function", "Expected Settings export");
assert.equal(typeof AgentStorage, "function", "Expected AgentStorage export");
assert.equal(typeof HistoryStorage, "function", "Expected HistoryStorage export");
assert.equal(typeof SessionIndex?.recordSessionTitle, "function", "Expected SessionIndex export");
assert.equal(typeof AgentSession, "function", "Expected AgentSession export");
assert.equal(typeof StatusLineHost?.getSettings, "function", "Expected StatusLineHost export");
assert.equal(typeof statusLineHost?.getSettings, "function", "Expected statusLineHost export");
assert.ok(Array.isArray(BUILTIN_SLASH_COMMANDS) && BUILTIN_SLASH_COMMANDS.length > 0, "Expected BUILTIN_SLASH_COMMANDS");
assert.equal(typeof MCPManager, "function", "Expected MCPManager export");
assert.equal(typeof loadSkills, "function", "Expected loadSkills export");
assert.equal(typeof setHostDefaultStreamFn, "function", "Expected setHostDefaultStreamFn export");
assert.equal(typeof getHostDefaultStreamFn, "function", "Expected getHostDefaultStreamFn export");
assert.equal(typeof capToolOutput, "function", "Expected capToolOutput export");
assert.equal(piAiBarrelShim.streamSimple, streamSimple, "pi-ai-barrel-shim must re-export streamSimple from pi-ai-stream-stub");
assert.equal(piAiBarrelShim.completeSimple, completeSimple, "pi-ai-barrel-shim must re-export completeSimple from pi-ai-stream-stub");
assert.equal(piAiBarrelShim.setHostDefaultStreamFn, setHostDefaultStreamFn, "pi-ai-barrel-shim must re-export setHostDefaultStreamFn");
assert.equal(piAiBarrelShim.getHostDefaultStreamFn, getHostDefaultStreamFn, "pi-ai-barrel-shim must re-export getHostDefaultStreamFn");

// 1b. HostBridge default streamFn routing (pi-ai-stream-stub + pi-ai-barrel-shim) & capToolOutput defense-in-depth.
{
	const testModel = {
		id: "claude-sonnet-4-5",
		name: "Claude Sonnet 4.5",
		api: "anthropic-messages",
		provider: "anthropic-main",
		baseUrl: "",
		reasoning: false,
		input: ["text"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow: 200_000,
		maxTokens: 8_192,
	} as any;
	const testCtx = {
		systemPrompt: "Summarize",
		messages: [{ role: "user", content: "Hello", timestamp: Date.now() }],
	} as any;

	// (1) Before setHostDefaultStreamFn, streamSimple yields DIRECT_STREAM_DISABLED_MSG
	assert.equal(getHostDefaultStreamFn(), undefined, "defaultHostStreamFn must start undefined");
	const disabledStubMsg = await streamSimple(testModel, testCtx).result();
	assert.equal(disabledStubMsg.stopReason, "error");
	assert.equal(disabledStubMsg.errorMessage, DIRECT_STREAM_DISABLED_MSG);

	const disabledBarrelMsg = await piAiBarrelShim.streamSimple(testModel, testCtx).result();
	assert.equal(disabledBarrelMsg.stopReason, "error");
	assert.equal(disabledBarrelMsg.errorMessage, DIRECT_STREAM_DISABLED_MSG);

	// (2) After setHostDefaultStreamFn(mockFn), stream/streamSimple/complete/completeSimple delegate cleanly
	let mockCalls = 0;
	const mockStreamFn = (model: any) => {
		mockCalls += 1;
		const s = piAiBarrelShim.createAssistantMessageEventStream();
		const msg = {
			role: "assistant" as const,
			content: [{ type: "text" as const, text: `delegated:${mockCalls}` }],
			api: model.api,
			provider: model.provider,
			model: model.id,
			usage: {
				input: 10,
				output: 5,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 15,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
			},
			stopReason: "stop" as const,
			timestamp: Date.now(),
		};
		queueMicrotask(() => {
			s.push({ type: "done", reason: "stop", message: msg });
		});
		return s;
	};
	setHostDefaultStreamFn(mockStreamFn);
	assert.equal(getHostDefaultStreamFn(), mockStreamFn);

	const stubStreamed = await streamSimple(testModel, testCtx).result();
	assert.equal(stubStreamed.stopReason, "stop");
	assert.equal(stubStreamed.content[0].text, "delegated:1");
	assert.equal(stubStreamed.errorMessage, undefined);

	const stubCompleted = await completeSimple(testModel, testCtx);
	assert.equal(stubCompleted.stopReason, "stop");
	assert.equal(stubCompleted.content[0].text, "delegated:2");

	const barrelStreamed = await piAiBarrelShim.streamSimple(testModel, testCtx).result();
	assert.equal(barrelStreamed.stopReason, "stop");
	assert.equal(barrelStreamed.content[0].text, "delegated:3");

	const barrelCompleted = await piAiBarrelShim.completeSimple(testModel, testCtx);
	assert.equal(barrelCompleted.stopReason, "stop");
	assert.equal(barrelCompleted.content[0].text, "delegated:4");
	assert.equal((await complete(testModel, testCtx)).content[0].text, "delegated:5");
	assert.equal((await stream(testModel, testCtx).result()).content[0].text, "delegated:6");

	// Synchronous throw inside host streamFn must emit error event rather than crashing synchronously
	setHostDefaultStreamFn(() => {
		throw new Error("boom-sync");
	});
	const syncThrowMsg = await streamSimple(testModel, testCtx).result();
	assert.equal(syncThrowMsg.stopReason, "error");
	assert.equal(syncThrowMsg.errorMessage, "boom-sync");

	// Re-entrancy guard: synchronous recursive call inside host streamFn must abort instead of recursing infinitely
	setHostDefaultStreamFn((m: any, c: any) => streamSimple(m, c));
	const reentrantMsg = await streamSimple(testModel, testCtx).result();
	assert.equal(reentrantMsg.stopReason, "error");
	assert.ok(reentrantMsg.errorMessage?.includes("Re-entrant"), `Expected re-entrancy guard message, got ${reentrantMsg.errorMessage}`);

	// Promise-proxy abort short-circuit: never-resolving Promise + AbortController resolves immediately on abort()
	{
		setHostDefaultStreamFn((() => new Promise(() => {})) as any);
		const controller = new AbortController();
		const proxy = streamSimple(testModel, testCtx, { signal: controller.signal });
		controller.abort(new Error("aborted-in-flight"));
		const abortedMsg = await Promise.race([
			proxy.result(),
			new Promise<never>((_, reject) =>
				setTimeout(() => reject(new Error("proxy.result() did not resolve immediately on abort()")), 200),
			),
		]);
		assert.equal(abortedMsg.stopReason, "aborted");
		assert.equal(abortedMsg.errorMessage, "aborted-in-flight");

		// Pre-aborted signal must also resolve immediately as aborted
		const preAborted = new AbortController();
		preAborted.abort("pre-aborted");
		const preAbortedMsg = await Promise.race([
			streamSimple(testModel, testCtx, { signal: preAborted.signal }).result(),
			new Promise<never>((_, reject) =>
				setTimeout(() => reject(new Error("pre-aborted proxy.result() did not resolve immediately")), 200),
			),
		]);
		assert.equal(preAbortedMsg.stopReason, "aborted");
		assert.equal(preAbortedMsg.errorMessage, "pre-aborted");
	}

	// Promise-proxy settled path detaches abort listener so post-settlement abort() is a no-op
	{
		let listenerRemoved = false;
		const innerStream = piAiBarrelShim.createAssistantMessageEventStream();
		const doneMsg = {
			role: "assistant" as const,
			content: [{ type: "text" as const, text: "settled-ok" }],
			api: testModel.api,
			provider: testModel.provider,
			model: testModel.id,
			usage: {
				input: 1,
				output: 1,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 2,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
			},
			stopReason: "stop" as const,
			timestamp: Date.now(),
		};
		setHostDefaultStreamFn((() => Promise.resolve(innerStream)) as any);
		const controller = new AbortController();
		const origRemove = controller.signal.removeEventListener.bind(controller.signal);
		controller.signal.removeEventListener = ((...args: Parameters<AbortSignal["removeEventListener"]>) => {
			if (args[0] === "abort") listenerRemoved = true;
			return origRemove(...args);
		}) as AbortSignal["removeEventListener"];
		const proxy = streamSimple(testModel, testCtx, { signal: controller.signal });
		queueMicrotask(() => {
			innerStream.push({ type: "done", reason: "stop", message: doneMsg });
		});
		const settledMsg = await proxy.result();
		assert.equal(settledMsg.stopReason, "stop");
		assert.equal(settledMsg.content[0].text, "settled-ok");
		assert.equal(listenerRemoved, true, "abort listener must be detached once Promise settles");
		controller.abort();
	}

	setHostDefaultStreamFn(undefined);

	// (3) capToolOutput truncates 500 KB string strictly below maxChars while preserving head, tail, and marker
	assert.equal(capToolOutput("short output", 48_000), "short output");
	const bigHead = "HEAD_MARKER_".padEnd(100, "A");
	const bigTail = "TAIL_MARKER_".padStart(100, "Z");
	const big500Kb = bigHead + "M".repeat(500_000 - bigHead.length - bigTail.length) + bigTail;
	assert.equal(big500Kb.length, 500_000);

	const cappedRead = capToolOutput(big500Kb, 48_000);
	assert.ok(cappedRead.length < 48_000, `Expected length < 48000, got ${cappedRead.length}`);
	assert.ok(cappedRead.startsWith(bigHead), "capToolOutput must preserve head");
	assert.ok(cappedRead.endsWith(bigTail), "capToolOutput must preserve tail");
	assert.ok(
		cappedRead.includes("output truncated by VibeArbor safety cap: removed "),
		"capToolOutput must include truncation marker",
	);

	const cappedBash = capToolOutput(big500Kb, 24_000);
	assert.ok(cappedBash.length < 24_000, `Expected length < 24000, got ${cappedBash.length}`);
	assert.ok(cappedBash.startsWith(bigHead));
	assert.ok(cappedBash.endsWith(bigTail));

	// (3b) capToolOutput surrogate-pair boundary guard & strict < maxChars on small caps
	const loneSurrogateRe = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;

	// Place "🚀" right across both head (headLen - 1 = 698) and tail (tailStart - 1 = total - 249 - 1) cut boundaries for maxChars = 1000
	{
		const max = 1_000;
		const budget = max - 1;
		const headCut = Math.floor(budget * 0.7); // 699 -> high surrogate at 698, low at 699
		const tailLen = Math.floor(budget * 0.25); // 249 -> low surrogate at tailStart
		const total = 2_000;
		const tailCut = total - tailLen;
		const chars = Array.from({ length: total }, () => "X");
		chars[headCut - 1] = "\uD83D";
		chars[headCut] = "\uDE80";
		chars[tailCut - 1] = "\uD83D";
		chars[tailCut] = "\uDE80";
		const straddling = chars.join("");
		assert.ok(!loneSurrogateRe.test(straddling), "Test input must have valid surrogate pairs");

		const capped = capToolOutput(straddling, max);
		assert.ok(capped.length < max, `Expected length < ${max}, got ${capped.length}`);
		assert.ok(!loneSurrogateRe.test(capped), "capToolOutput must not emit lone surrogates at head/tail boundaries");
	}

	// Place "🚀" across odd/even boundaries and small maxChars values (10, 50, 200)
	const emojiEven = "🚀".repeat(500);
	const emojiOdd = "A" + "🚀".repeat(500);
	for (const smallMax of [10, 50, 200]) {
		for (const sample of [emojiEven, emojiOdd, "X".repeat(smallMax)]) {
			const res = capToolOutput(sample, smallMax);
			assert.ok(res.length < smallMax, `Expected length < ${smallMax}, got ${res.length} for input len ${sample.length}`);
			assert.ok(!loneSurrogateRe.test(res), `capToolOutput(${smallMax}) emitted a lone surrogate`);
		}
	}
	assert.equal(capToolOutput("🚀abc", 2), "");
}

// 1b. App Store compliance check: zero external billing / Stencil Cloud UI strings in bundle.
{
	const bundleText = await bundleFile.text();
	const forbiddenPatterns: Array<[string, RegExp]> = [
		["omp pass", /omp pass/i],
		["Stencil Cloud", /Stencil Cloud/i],
		["plan_past_due", /plan_past_due/i],
		["insufficient_credits", /insufficient_credits/i],
		["/v1/media/", /\/v1\/media\//i],
	];
	for (const [label, regex] of forbiddenPatterns) {
		assert.ok(!regex.test(bundleText), `omp-ios.bundle.js must not contain forbidden App Store string '${label}'`);
	}
}

// 2. WASM loaded (19.9.2) + smokeCheck() ANSI/diff/highlight/brand.
{
	const probeEvents: Array<Record<string, unknown>> = [];
	const probeRuntime = new OmpAgentRuntime({
		dark: true,
		columns: 80,
		rows: 24,
		transport: (msg: Record<string, unknown>) => probeEvents.push(msg),
	});
	const status = await probeRuntime.init(wasmBytes);
	assert.equal(status.ompVersion, "19.9.2");
	assert.equal(status.wasmLoaded, true, `WASM failed to load: ${status.wasmError}`);
	assert.equal(status.statusLineReady, true);
	assert.ok((status.slashCommandCount as number) >= BUILTIN_SLASH_COMMANDS.length);
	assert.equal(typeof status.mcpServerCount, "number");
	assert.ok(typeof status.sessionId === "string" && status.sessionId.length > 0);
	assert.ok(
		probeEvents.some(e => e.type === "runtime.ready" && e.statusLineReady === true),
		"Expected runtime.ready with statusLineReady=true",
	);

	const smoke = await probeRuntime.smokeCheck();
	assert.equal(await warmHighlighter(), undefined, "warmHighlighter() must remain a no-op after WASM init");
	const reservedCmds = shellReservedCommandNames();
	assert.ok(Array.isArray(reservedCmds) && reservedCmds.includes("if") && reservedCmds.includes("cd"), "shellReservedCommandNames() must include POSIX reserved words and builtins");
	const editStore = new EditStore();
	const tag = editStore.recordSnapshot("/workspace/demo.ts", "const a = 1;\n");
	assert.ok(typeof tag === "string" && tag.length === 4);
	editStore.close();
	assert.equal(smoke.wasmTarget, "wasm32-wasip1");
	assert.ok((smoke.visibleWidth as number) > 0, "visibleWidth should be > 0");
	assert.equal(smoke.highlightHasANSI, true, "highlightCode should emit ANSI");
	assert.ok((smoke.diffCount as number) > 0, "diffWords should return diff entries");
	assert.equal(smoke.tuiHasANSI, true, "AppFrame should emit ANSI");
	assert.equal(smoke.tuiContainsBrand, true, "TUI frame should contain brand/version");
	console.log(
		`[2/5] WASM + smokeCheck OK (version=${status.wasmVersion}, slashCommands=${status.slashCommandCount}, tuiBytes=${smoke.tuiOutputBytes})`,
	);
}

// 3. VFS hydration (exact Swift payload shapes, root aliasing, Layer 2 .json read, FD table, renameSync, EACCES invalidation)
//    + flat ompKV hydration & numeric history sort + SessionIndex dedup + SessionManager JSONL round-trip.
{
	resetVfsForTest();
	SessionIndex.resetSessionIndexForTest();
	const vfsRpcs: Array<Record<string, unknown>> = [];
	const kvRpcs: Array<Record<string, unknown>> = [];
	setVfsTransport((msg: Record<string, unknown>) => vfsRpcs.push(msg));
	setOmpStoreTransport((msg: Record<string, unknown>) => kvRpcs.push(msg));

	hydrateVfs({
		dirs: ["/workspace/project", "/workspace/sessions"],
		files: { "/workspace/project/README.md": "# VibeArbor M7\n" },
	});
	assert.equal(vfsStore.readFileSync("/workspace/project/README.md", "utf8"), "# VibeArbor M7\n");

	applyExternalChange("/workspace/project/ext.txt", { kind: "file", content: "external" });
	assert.equal(vfsStore.readFileSync("/workspace/project/ext.txt", "utf8"), "external");
	assert.equal(vfsRpcs.length, 0, "applyExternalChange must not emit write-through RPCs");
	applyExternalChange("/workspace/project/ext.txt", null);
	assert.equal(vfsStore.existsSync("/workspace/project/ext.txt"), false);

	// Virtual FD table + coalesced write-through
	vfsStore.mkdirSync("/workspace/project/logs", { recursive: true });
	const fd = vfsStore.openSync("/workspace/project/logs/app.log", "w+");
	const enc = new TextEncoder();
	const dec = new TextDecoder();
	assert.equal(vfsStore.writeSync(fd, enc.encode("line1\n")), 6);
	assert.equal(vfsStore.writeSync(fd, "line2\n"), 6);
	assert.equal(vfsStore.fstatSync(fd).size, 12);
	assert.equal(vfsStore.fstatSync(fd, { bigint: true }).size, 12n);
	const readBuf = new Uint8Array(12);
	assert.equal(vfsStore.readSync(fd, readBuf, 0, 12, 0), 12);
	assert.equal(dec.decode(readBuf), "line1\nline2\n");
	vfsStore.fsyncSync(fd);
	vfsStore.closeSync(fd);
	await flushVfsWrites();
	assert.ok(vfsRpcs.some(r => r.type === "vfs.mkdir" && r.path === "/workspace/project/logs"));
	assert.ok(vfsRpcs.some(r => r.path === "/workspace/project/logs/app.log"));

	// SessionManager JSONL round-trip via VFS
	vfsRpcs.length = 0;
	const sm1 = SessionManager.create("/workspace/project", "/workspace/sessions");
	sm1.appendMessage({ role: "user", content: [{ type: "text", text: "Hello M7 VFS!" }], timestamp: Date.now() });
	sm1.appendMessage({
		role: "assistant",
		content: [{ type: "text", text: "Hi from real SessionManager!" }],
		api: "openai-completions",
		provider: "mock",
		model: "mock/model",
		usage: { input: 10, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 15, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
		stopReason: "stop",
		timestamp: Date.now(),
	});
	await sm1.setSessionName("M7 Proof Session");
	await sm1.flush();
	await flushVfsWrites();
	const sessionFile = sm1.getSessionFile();
	assert.ok(sessionFile && vfsStore.existsSync(sessionFile));
	const sm2 = await SessionManager.open(sessionFile, "/workspace/sessions");
	assert.equal(sm2.getSessionId(), sm1.getSessionId());
	assert.equal(sm2.getSessionName(), "M7 Proof Session");

	// Exact Swift payload shapes, Layer 2 XHR JSON read, root aliasing, EACCES invalidation, flat ompKV & numeric history sort
	resetVfsForTest();
	SessionIndex.resetSessionIndexForTest();
	vfsRpcs.length = 0;
	kvRpcs.length = 0;

	const prevXHR = (globalThis as any).XMLHttpRequest;
	const xhrCalls: Array<{ op: string; path: string; token: string }> = [];
	const toB64 = (s: string) => Buffer.from(s, "utf8").toString("base64");
	const fromB64Url = (s: string) => {
		const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
		return Buffer.from(s.replace(/-/g, "+").replace(/_/g, "/") + pad, "base64").toString("utf8");
	};
	const futureSec = Math.floor(Date.now() / 1000) + 3600;
	const realWorktree = "/var/mobile/Containers/Shared/AppGroup/app/worktrees/demo";
	const realOmpRoot = "/var/mobile/Containers/Shared/AppGroup/app/omp";
	const cfgYaml = "theme: dark\n";
	const readmeText = "# Swift Hydrated\n";
	const jsonPayload = '{"key":"value","nested":[1,2,3]}';

	(globalThis as any).XMLHttpRequest = class MockSwiftBridgeXHR {
		#headers = new Map<string, string>();
		#url = "";
		status = 404;
		responseText = "";
		open(_m: string, url: string) { this.#url = url; }
		setRequestHeader(k: string, v: string) { this.#headers.set(k.toLowerCase(), v); }
		send() {
			const op = this.#url.split("/").pop() ?? "";
			const p = fromB64Url(this.#headers.get("x-va-vfs-path") ?? "");
			const token = this.#headers.get("x-va-bridge-token") ?? "";
			xhrCalls.push({ op, path: p, token });
			if (op === "stat" && p === `${realWorktree}/package.json`) {
				this.status = 200;
				this.responseText = JSON.stringify({ isFile: true, isDirectory: false, isSymbolicLink: false, size: jsonPayload.length, mode: 0o100644, mtimeMs: 5000 });
				return;
			}
			if (op === "read" && p === `${realWorktree}/package.json`) {
				this.status = 200;
				this.responseText = JSON.stringify({ found: true, kind: "file", contentBase64: toB64(jsonPayload), size: jsonPayload.length, mtimeMs: 5000, mode: 0o644 });
				return;
			}
			this.status = 404;
			this.responseText = JSON.stringify({ code: "ENOENT", error: "Not found" });
		}
	};

	setVfsBridgeConfig({ token: "" });
	assert.equal(vfsStore.existsSync("/workspace/unauthenticated.txt"), false);
	assert.equal(xhrCalls.length, 0, "Empty bridgeToken must cause zero Layer 2 XHR calls");

	handleHostMessage({
		type: "runtime.hydrate",
		vfs: {
			ompConfigRoot: realOmpRoot,
			worktreeRoot: realWorktree,
			bridgeToken: "swift-csprng-token-123",
			entries: [
				{ path: realOmpRoot, relativePath: "", rootKind: "ompConfig", isDirectory: true, size: 0, mtimeMs: 1000 },
				{ path: `${realOmpRoot}/agent`, relativePath: "agent", rootKind: "ompConfig", isDirectory: true, size: 0, mtimeMs: 1000 },
				{ path: `${realOmpRoot}/agent/config.yml`, relativePath: "agent/config.yml", rootKind: "ompConfig", isDirectory: false, size: cfgYaml.length, mtimeMs: 1000, contentBase64: toB64(cfgYaml) },
				{ path: realWorktree, relativePath: "", rootKind: "worktree", isDirectory: true, size: 0, mtimeMs: 1000 },
				{ path: `${realWorktree}/README.md`, relativePath: "README.md", rootKind: "worktree", isDirectory: false, size: readmeText.length, mtimeMs: 1000, contentBase64: toB64(readmeText) },
			],
		},
		ompKV: {
			agent: { "modelUsage:mock/b": "100", "cache:ck1": JSON.stringify({ value: "cv1", expiresAtSec: futureSec }) },
			history: {
				"entry:10": JSON.stringify({ id: 10, prompt: "tenth prompt", created_at: 2000, useCount: 1 }),
				"entry:2": JSON.stringify({ id: 2, prompt: "second prompt", created_at: 1500, useCount: 1 }),
			},
			sessionIndex: {
				"title:s1": "\"Name\"",
				"recap:s1:1": JSON.stringify({ sessionId: "s1", cwd: realWorktree, recap: "Initial recap", createdAt: 100 }),
				"recap:s1:dup": JSON.stringify({ sessionId: "s1", cwd: realWorktree, recap: "Initial recap", createdAt: 100 }),
			},
		},
	});

	assert.equal(vfsStore.readFileSync("/workspace/.omp/agent/config.yml", "utf8"), cfgYaml);
	assert.equal(vfsStore.readFileSync("/workspace/README.md", "utf8"), readmeText);

	const agentStorage = await AgentStorage.open();
	assert.equal(agentStorage.getCache("ck1"), "cv1");
	const history = HistoryStorage.open();
	assert.deepEqual(history.getRecent(10).map((e: any) => e.id), [10, 2]);
	assert.equal(SessionIndex.lookupSessionTitle("s1"), "Name");
	assert.equal(SessionIndex.listSessionRecaps({ sessionIds: ["s1"] }).length, 1);

	// Layer 2 .json read
	xhrCalls.length = 0;
	const stJson = vfsStore.statSync("/workspace/package.json")!;
	assert.equal(stJson.size, jsonPayload.length);
	assert.equal(vfsStore.readFileSync("/workspace/package.json", "utf8"), jsonPayload);
	assert.deepEqual(xhrCalls.map(c => c.op), ["stat", "read"]);

	// EACCES invalidation
	const vfsErrors: Array<Record<string, unknown>> = [];
	setVfsErrorHandler((err: any) => vfsErrors.push(err));
	vfsRpcs.length = 0;
	vfsStore.writeFileSync("/workspace/.env", "SECRET=1");
	await flushVfsWrites();
	const envReq = vfsRpcs.find(r => r.type === "vfs.write" && r.path === `${realWorktree}/.env`);
	assert.ok(envReq?.requestId);
	handleHostMessage({ type: "vfs.result", requestId: envReq!.requestId, ok: false, code: "EACCES", denied: true, error: "Denied" });
	assert.equal(vfsErrors.length, 1);
	assert.equal(vfsStore.existsSync("/workspace/.env"), false);
	setVfsErrorHandler(null);

	// renameSync self-descendant guard + open FD path update
	vfsStore.mkdirSync("/workspace/a/sub", { recursive: true });
	vfsStore.writeFileSync("/workspace/a/sub/f.txt", "hello");
	assert.throws(() => vfsStore.renameSync("/workspace/a", "/workspace/a/b"), (err: any) => err?.code === "EINVAL");
	const openInA = vfsStore.openSync("/workspace/a/sub/f.txt", "a+");
	vfsStore.renameSync("/workspace/a", "/workspace/target");
	vfsRpcs.length = 0;
	vfsStore.writeFileSync(openInA, "-world");
	assert.equal(vfsStore.readFileSync(openInA, "utf8"), "hello-world");
	await flushVfsWrites();
	assert.ok(vfsRpcs.some(r => r.path === `${realWorktree}/target/sub/f.txt`));
	vfsStore.closeSync(openInA);

	(globalThis as any).XMLHttpRequest = prevXHR;
	setVfsTransport(null);
	setOmpStoreTransport(null);
	console.log("[3/5] VFS Layer 1/2/3 + aliasing + FD/rename + EACCES + flat ompKV + SessionIndex dedup OK");
}

// 4. llm.streamUsage (real costUsd > 0 via model-registry-shim), mcp-host-access-shim, pi-natives-vcs-shim, providers.sync, agents.* RPC.
{
	resetVfsForTest();
	resetVcsForTest();
	modelRegistryShim.resetForTest();

	const bridgeMessages: Array<Record<string, unknown>> = [];
	const bridge = getDefaultHostBridge();
	bridge.setTransport((msg: Record<string, unknown>) => bridgeMessages.push(msg));

	// providers.sync with googleGemini + anthropic
	handleHostMessage({
		type: "providers.sync",
		providers: [
			{
				id: "anthropic-main",
				kind: "anthropic",
				displayName: "Anthropic",
				baseURL: "https://api.anthropic.com",
				defaultModel: "claude-sonnet-4-5",
				models: ["claude-sonnet-4-5", "claude-opus-4-5"],
				isLANEndpoint: false,
				hasKey: true,
			},
			{
				id: "google-main",
				kind: "googleGemini",
				displayName: "Google Gemini",
				baseURL: "https://generativelanguage.googleapis.com/v1beta",
				defaultModel: "gemini-2.5-flash",
				models: ["gemini-2.5-flash"],
				isLANEndpoint: false,
				hasKey: true,
			},
		],
		selectedProviderId: "anthropic-main",
	});
	assert.equal(modelRegistryShim.getApiKey("anthropic-main"), NATIVE_KEYCHAIN_SENTINEL);
	const gemini = modelRegistryShim.findModel("google-main", "gemini-2.5-flash");
	assert.equal(gemini?.api, "google-generative-ai");

	const selected = modelRegistryShim.getSelectedModel()!;
	assert.ok((selected.cost?.input ?? 0) > 0, "Expected catalog pricing for claude-sonnet-4-5");
	const streamFn = bridge.createHostStreamFn(() => "anthropic-main");
	const stream = streamFn(
		selected as any,
		{ systemPrompt: "Be concise.", messages: [{ role: "user", content: "Hi", timestamp: Date.now() }] } as any,
		{ maxTokens: 1024 } as any,
	);
	const startMsg = bridgeMessages.find(m => m.type === "llm.streamStart")!;
	const streamId = String(startMsg.streamId);
	handleHostMessage({ type: "llm.streamDelta", streamId, delta: "Hi!" });
	handleHostMessage({
		type: "llm.streamUsage",
		streamId,
		usage: { inputTokens: 1000, outputTokens: 200, cacheReadTokens: 0, cacheWriteTokens: 0, reasoningTokens: 40, durationMs: 300, ttftMs: 50 },
	});
	handleHostMessage({ type: "llm.streamDone", streamId });
	const assistantMsg = await stream.result();
	assert.ok(assistantMsg.usage.cost.total > 0, `Expected costUsd > 0, got ${assistantMsg.usage.cost.total}`);

	// mcp-host-access-shim: stdio rejection + omp/* interception + HTTP NDJSON round-trip
	const mcpAccess = await mcpHostAccess();
	await assert.rejects(
		() => mcpAccess.resolve({ transport: "stdio", command: "npx", args: [], cwd: "/workspace", env: {}, spawnEnv: {}, timeoutMs: 1000 }),
		(err: any) => err?.message === STDIO_UNAVAILABLE_ERROR,
	);
	bridgeMessages.length = 0;
	const remoteSpec = { transport: "http" as const, url: "https://mcp.example.com/rpc", timeoutMs: 5000 };
	const resPromise = mcpAccess.resolve(remoteSpec);
	const resReq = bridgeMessages.find(m => m.type === "mcp.resolve")!;
	handleHostMessage({ type: "mcp.resolved", requestId: resReq.requestId, ok: true, transport: "http" });
	assert.equal((await resPromise).era, "modern");

	const attPromise = mcpAccess.attach({ spec: remoteSpec, era: "modern", name: "http-mcp", instance: "1", idleMs: 0 });
	const attReq = bridgeMessages.find(m => m.type === "mcp.attach")!;
	handleHostMessage({ type: "mcp.attached", requestId: attReq.requestId, tunnelId: attReq.tunnelId, ok: true });
	const att = await attPromise;
	const chunks: string[] = [];
	const dec = new TextDecoder();
	att.tunnel.start(c => chunks.push(dec.decode(c)), () => {});
	const sendBefore = bridgeMessages.filter(m => m.type === "mcp.send").length;
	att.tunnel.send('{"jsonrpc":"2.0","method":"omp/roots","params":{}}\n');
	assert.equal(bridgeMessages.filter(m => m.type === "mcp.send").length, sendBefore, "omp/* must be intercepted locally");
	att.tunnel.send('{"jsonrpc":"2.0","id":1,"method":"tools/list"}\n');
	assert.equal(bridgeMessages.filter(m => m.type === "mcp.send").length, sendBefore + 1);
	handleHostMessage({ type: "mcp.data", tunnelId: attReq.tunnelId, data: '{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}' });
	assert.equal(chunks[0], '{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}\n');
	att.release();

	// pi-natives-vcs-shim: .git/HEAD, snapshot cache, runPostCheckoutHook no-op
	hydrateVfs({
		dirs: ["/workspace/vcs-repo/.git/refs/heads"],
		files: {
			"/workspace/vcs-repo/.git/HEAD": "ref: refs/heads/feat/m7-3a\n",
			"/workspace/vcs-repo/.git/refs/heads/feat/m7-3a": "deadbeef1234567890deadbeef1234567890abcd\n",
		},
	});
	const repo = vcsShim.git("/workspace/vcs-repo")!;
	assert.equal(repo.headSync().kind, "ref");
	assert.equal(repo.headSync().branch, "feat/m7-3a");
	const hook = await vcsShim.runPostCheckoutHook("/workspace/vcs-repo", "deadbeef");
	assert.equal(hook.exitCode, 1);

	// agents.* RPC
	const listP = bridge.agentsList({ worktreeRoot: "/workspace/vcs-repo" });
	const listReq = bridgeMessages.find(m => m.type === "agents.list")!;
	handleHostMessage({ type: "agents.result", requestId: listReq.requestId, ok: true, data: [{ id: "a1" }] });
	assert.equal((await listP).ok, true);

	// Switching providers with a shared model ID must pick the new provider's defaultModel.
	modelRegistryShim.resetForTest();
	const sharedProviders = [
		{
			id: "provider-a",
			kind: "openai",
			displayName: "Provider A",
			baseURL: "https://a.example.com/v1",
			defaultModel: "shared-model",
			models: ["shared-model", "a-only"],
			isLANEndpoint: false,
			hasKey: true,
		},
		{
			id: "provider-b",
			kind: "openai",
			displayName: "Provider B",
			baseURL: "https://b.example.com/v1",
			defaultModel: "b-default",
			models: ["shared-model", "b-default"],
			isLANEndpoint: false,
			hasKey: true,
		},
	];
	handleHostMessage({
		type: "providers.sync",
		providers: sharedProviders,
		selectedProviderId: "provider-a",
	});
	assert.equal(modelRegistryShim.getSelectedProviderId(), "provider-a");
	assert.equal(modelRegistryShim.getSelectedModelId(), "shared-model");

	handleHostMessage({
		type: "providers.sync",
		providers: sharedProviders,
		selectedProviderId: "provider-b",
	});
	assert.equal(modelRegistryShim.getSelectedProviderId(), "provider-b");
	assert.equal(
		modelRegistryShim.getSelectedModelId(),
		"b-default",
		"Switching providers must pick the new provider's defaultModel even if both share a model ID",
	);

	let silentListenerFired = false;
	const unsubSilent = modelRegistryShim.onChange(() => {
		silentListenerFired = true;
	});
	const beforeModelChangedCount = bridgeMessages.filter(m => m.type === "model.changed").length;
	modelRegistryShim.setSelectedModelSilently("provider-b", "shared-model");
	assert.equal(modelRegistryShim.getSelectedModelId(), "shared-model");
	assert.equal(silentListenerFired, false, "setSelectedModelSilently must not fire onChange listeners");
	assert.equal(
		bridgeMessages.filter(m => m.type === "model.changed").length,
		beforeModelChangedCount,
		"setSelectedModelSilently must not emit model.changed",
	);
	unsubSilent();

	// M10.3-JS: HostDiscoveredModel + modelCatalog support in ModelRegistryShim
	modelRegistryShim.resetForTest();
	handleHostMessage({
		type: "providers.sync",
		providers: [
			{
				id: "openrouter-main",
				kind: "openRouter",
				displayName: "OpenRouter",
				baseURL: "https://openrouter.ai/api/v1",
				defaultModel: "",
				models: [],
				apiKey: "sk-raw-secret-key-999",
				modelCatalog: [
					{
						id: "anthropic/claude-sonnet-4.5",
						name: "Claude Sonnet 4.5 (1M)",
						contextWindow: 1_000_000,
						maxTokens: 64_000,
						reasoning: true,
						vision: true,
						inputCostPerMillion: 3,
						outputCostPerMillion: 15,
					},
					{
						id: "  deepseek/deepseek-v4.1-flash-1214  ",
						name: "DeepSeek V4.1 Flash",
						contextWindow: 1_000_000,
						maxTokens: 65_536,
						reasoning: true,
						vision: true,
						inputCostPerMillion: 0.14,
						outputCostPerMillion: 0.28,
						cacheReadCostPerMillion: 0.014,
						cacheWriteCostPerMillion: 0.14,
					},
					{
						id: "deepseek/deepseek-v4.1-flash-1214",
						name: "Duplicate Should Be Deduped",
						contextWindow: 4_096,
					},
					{
						id: "meta-llama/llama-4-scout",
						name: "Llama 4 Scout",
						contextWindow: Number.NaN,
						maxTokens: -10,
						reasoning: false,
						vision: false,
						inputCostPerMillion: -1,
						outputCostPerMillion: Number.POSITIVE_INFINITY,
					},
				],
				isLANEndpoint: false,
				hasKey: true,
			},
		],
		selectedProviderId: "openrouter-main",
	});

	const availableCatalogModels = modelRegistryShim.getAvailableModels();
	assert.equal(availableCatalogModels.length, 3, "modelCatalog should deduplicate by trimmed id");
	assert.deepEqual(
		availableCatalogModels.map((m: any) => m.id),
		["anthropic/claude-sonnet-4.5", "deepseek/deepseek-v4.1-flash-1214", "meta-llama/llama-4-scout"],
	);
	assert.equal(
		modelRegistryShim.getSelectedModelId(),
		"anthropic/claude-sonnet-4.5",
		"Empty defaultModel should fall back to first modelCatalog entry",
	);

	const deepseekModel = availableCatalogModels.find((m: any) => m.id === "deepseek/deepseek-v4.1-flash-1214")!;
	assert.ok(deepseekModel, "Expected deepseek/deepseek-v4.1-flash-1214 in getAvailableModels()");
	assert.equal(deepseekModel.name, "DeepSeek V4.1 Flash");
	assert.equal(deepseekModel.contextWindow, 1_000_000);
	assert.equal(deepseekModel.maxTokens, 65_536);
	assert.equal(deepseekModel.reasoning, true);
	assert.ok(Array.isArray(deepseekModel.input) && deepseekModel.input.includes("image"), "vision=true must include 'image'");
	assert.deepEqual(deepseekModel.cost, {
		input: 0.14,
		output: 0.28,
		cacheRead: 0.014,
		cacheWrite: 0.14,
	});

	const sonnetOverride = availableCatalogModels.find((m: any) => m.id === "anthropic/claude-sonnet-4.5")!;
	assert.equal(sonnetOverride.contextWindow, 1_000_000, "modelCatalog must override bundled contextWindow");

	const llamaFallback = availableCatalogModels.find((m: any) => m.id === "meta-llama/llama-4-scout")!;
	assert.equal(llamaFallback.contextWindow, 128_000, "NaN contextWindow must fall back to 128_000");
	assert.equal(llamaFallback.maxTokens, 8_192, "Negative maxTokens must fall back to 8_192");
	assert.deepEqual(llamaFallback.input, ["text"], "vision=false must produce ['text']");
	assert.deepEqual(llamaFallback.cost, { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 });

	// Verify zero raw API keys in getProviders() and getAvailableModels()
	const serializedProviders = JSON.stringify(modelRegistryShim.getProviders());
	const serializedAvailable = JSON.stringify(modelRegistryShim.getAvailableModels());
	assert.equal(serializedProviders.includes("sk-raw-secret-key-999"), false, "Raw API key must never appear in getProviders()");
	assert.equal(serializedAvailable.includes("sk-raw-secret-key-999"), false, "Raw API key must never appear in getAvailableModels()");
	assert.equal(modelRegistryShim.getProvider("openrouter-main")?.apiKeySentinel, NATIVE_KEYCHAIN_SENTINEL);

	// Select deepseek model and re-sync with non-empty defaultModel not in catalog -> keeps selected model & prepends defaultModel
	modelRegistryShim.selectModel("openrouter-main", "deepseek/deepseek-v4.1-flash-1214");
	assert.equal(modelRegistryShim.getSelectedModelId(), "deepseek/deepseek-v4.1-flash-1214");
	handleHostMessage({
		type: "providers.sync",
		providers: [
			{
				id: "openrouter-main",
				kind: "openRouter",
				displayName: "OpenRouter",
				baseURL: "https://openrouter.ai/api/v1",
				defaultModel: "explicit/override-model",
				models: [],
				modelCatalog: [
					{
						id: "anthropic/claude-sonnet-4.5",
						name: "Claude Sonnet 4.5",
						contextWindow: 200_000,
					},
					{
						id: "deepseek/deepseek-v4.1-flash-1214",
						name: "DeepSeek V4.1 Flash",
						contextWindow: 1_000_000,
						maxTokens: 65_536,
						reasoning: true,
						vision: true,
						inputCostPerMillion: 0.14,
						outputCostPerMillion: 0.28,
						cacheReadCostPerMillion: 0.014,
						cacheWriteCostPerMillion: 0.14,
					},
				],
				isLANEndpoint: false,
				hasKey: true,
			},
		],
		selectedProviderId: "openrouter-main",
	});
	assert.equal(
		modelRegistryShim.getSelectedModelId(),
		"deepseek/deepseek-v4.1-flash-1214",
		"Re-syncing must keep currently selected model when still present in modelCatalog",
	);
	assert.equal(
		modelRegistryShim.getAvailableModels("openrouter-main")[0]?.id,
		"explicit/override-model",
		"Explicit defaultModel not in modelCatalog must be prepended",
	);

	// Major #1: syncProviders with selectedModelId pointing to the 2nd model in modelCatalog selects it before onChange fires
	modelRegistryShim.resetForTest();
	let observedSelectedInOnChange: string | null = null;
	const unsubSelectedModelCheck = modelRegistryShim.onChange(() => {
		observedSelectedInOnChange = modelRegistryShim.getSelectedModelId();
	});
	handleHostMessage({
		type: "providers.sync",
		providers: [
			{
				id: "openrouter-main",
				kind: "openRouter",
				displayName: "OpenRouter",
				baseURL: "https://openrouter.ai/api/v1",
				defaultModel: "anthropic/claude-sonnet-4.5",
				models: [],
				modelCatalog: [
					{
						id: "anthropic/claude-sonnet-4.5",
						name: "Claude Sonnet 4.5",
						contextWindow: 200_000,
					},
					{
						id: "deepseek/deepseek-v4.1-flash-1214",
						name: "DeepSeek V4.1 Flash",
						contextWindow: 1_000_000,
						maxTokens: 65_536,
						reasoning: true,
						vision: true,
					},
				],
				isLANEndpoint: false,
				hasKey: true,
			},
		],
		selectedProviderId: "openrouter-main",
		selectedModelId: "deepseek/deepseek-v4.1-flash-1214",
	});
	unsubSelectedModelCheck();
	assert.equal(
		observedSelectedInOnChange,
		"deepseek/deepseek-v4.1-flash-1214",
		"syncProviders must update #selectedModelId from payload.selectedModelId before firing onChange",
	);
	assert.equal(modelRegistryShim.getSelectedModelId(), "deepseek/deepseek-v4.1-flash-1214");

	console.log("[4/5] llm.streamUsage (costUsd>0) + mcp-host-access-shim + pi-natives-vcs-shim + providers.sync + agents.* OK");
}

// 5. Full upstream InteractiveMode + AppFrame mounted on interactive-driver.ts:
//    statusline (model + branch/dirty + tokens), sendPrompt tool loop + usage_update + thinking_delta,
//    slash commands, @file Tab completion, dual-surface resolvePermission + Shift+A/S/D, Ctrl+D / /exit preserving AgentSession!
{
	resetVfsForTest();
	resetVcsForTest();
	modelRegistryShim.resetForTest();

	const events: Array<Record<string, unknown>> = [];
	let tuiANSI = "";
	let tuiExited = false;

	const runtime = new OmpAgentRuntime({
		dark: true,
		columns: 120,
		rows: 36,
		transport: (msg: Record<string, unknown>) => {
			events.push(msg);
			if (msg.type === "tui.output") tuiANSI += String(msg.data ?? "");
			if (msg.type === "tui.exit") tuiExited = true;
			if (msg.type === "stats.launch" && typeof msg.requestId === "string") {
				const requestId = msg.requestId;
				const requestedPort = typeof msg.port === "number" ? msg.port : 3847;
				queueMicrotask(() => {
					handleHostMessage({
						type: "stats.launchResult",
						requestId,
						ok: true,
						url: `http://127.0.0.1:${requestedPort}/#/overview?range=24h`,
						port: requestedPort,
					});
				});
			}
			if (msg.type === "llm.streamStart") {
				const streamId = String(msg.streamId);
				const msgs = (msg.messages as Array<{ role: string }>) ?? [];
				const hasToolResult = msgs.some(m => m.role === "tool");
				queueMicrotask(() => {
					if (!hasToolResult) {
						handleHostMessage({
							type: "llm.streamToolCall",
							streamId,
							toolCallId: "tc-m7-1",
							name: "read",
							argumentsJSON: JSON.stringify({ path: "README.md" }),
						});
						handleHostMessage({ type: "llm.streamDone", streamId });
					} else {
						handleHostMessage({ type: "llm.streamDelta", streamId, delta: "Hello from real oh-my-pi InteractiveMode!" });
						handleHostMessage({
							type: "llm.streamUsage",
							streamId,
							usage: { inputTokens: 1200, outputTokens: 300, cacheReadTokens: 0, cacheWriteTokens: 0, reasoningTokens: 50, durationMs: 250, ttftMs: 40 },
						});
						handleHostMessage({ type: "llm.streamDone", streamId });
					}
				});
			}
			if (msg.type === "tool.execute") {
				const requestId = String(msg.requestId);
				queueMicrotask(() => {
					handleHostMessage({
						type: "tool.result",
						requestId,
						ok: true,
						outputSummary: "# Mock README",
						isError: false,
					});
				});
			}
			if (msg.type === "openrouter.keyInfo") {
				const requestId = String(msg.requestId);
				queueMicrotask(() => {
					handleHostMessage({
						type: "openrouter.keyInfoResult",
						requestId,
						ok: true,
						status: 200,
						json: JSON.stringify({
							data: {
								budgets: [
									{
										scope: "guardrail",
										guardrail_id: "gr-weekly",
										limit_usd: 25,
										spend_usd: 3.28,
										reset_interval: "weekly",
										resets_at: "2027-01-04T00:00:00.000Z",
									},
									{
										scope: "guardrail",
										guardrail_id: "gr-monthly",
										limit_usd: 100,
										spend_usd: 12.5,
										reset_interval: "monthly",
										resets_at: "2027-02-01T00:00:00.000Z",
									},
								],
							},
						}),
						error: null,
					});
				});
			}
		},
	});
	setDefaultHostBridge(runtime.bridge);

	await runtime.init(wasmBytes);
	assert.equal(typeof getHostDefaultStreamFn(), "function", "OmpAgentRuntime.init must register HostBridge defaultStreamFn");

	// Verify compaction / completeSimple routes through runtime.bridge without "Direct provider streaming is disabled"
	const sideCompactionMsg = await completeSimple(
		{
			id: "claude-sonnet-4-5",
			name: "Claude Sonnet 4.5",
			api: "anthropic-messages",
			provider: "anthropic-main",
			baseUrl: "",
			reasoning: false,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 200_000,
			maxTokens: 8_192,
		} as any,
		{
			systemPrompt: "Summarize turn prefix",
			messages: [
				{ role: "user", content: "hi", timestamp: Date.now() },
				{
					role: "toolResult",
					toolCallId: "tc-prev",
					toolName: "read",
					content: [{ type: "text", text: "previous file content" }],
					isError: false,
					timestamp: Date.now(),
				},
			],
		} as any,
	);
	assert.equal(sideCompactionMsg.stopReason, "stop");
	assert.ok(
		sideCompactionMsg.content[0]?.text?.includes("Hello from real oh-my-pi InteractiveMode!"),
		"completeSimple must route through HostBridge streamFn during session runtime",
	);

	// Verify TOOL_SPECS.execute applies capToolOutput (24_000 for bash, web_fetch & web_search, 48_000 for read)
	{
		const bashTool = runtime.agent!.state.tools.find((t: any) => t.name === "bash")!;
		const readTool = runtime.agent!.state.tools.find((t: any) => t.name === "read")!;
		const webFetchTool = runtime.agent!.state.tools.find((t: any) => t.name === "web_fetch")!;
		const webSearchTool = runtime.agent!.state.tools.find((t: any) => t.name === "web_search")!;
		assert.ok(webFetchTool, "Expected web_fetch tool in agent tools");
		assert.deepEqual(webFetchTool.parameters?.required, ["url"]);
		assert.deepEqual(webFetchTool.parameters?.properties?.format?.enum, ["markdown", "text", "raw"]);
		assert.ok(webSearchTool, "Expected web_search tool in agent tools");
		assert.deepEqual(webSearchTool.parameters?.required, ["query"]);
		assert.deepEqual(webSearchTool.parameters?.properties?.provider?.enum, ["brave", "tavily", "exa"]);
		assert.equal(webSearchTool.parameters?.properties?.maxResults?.type, "number");
		const origCallHostTool = runtime.bridge.callHostTool.bind(runtime.bridge);
		const hugeOutput = "B".repeat(200_000);
		(runtime.bridge as any).callHostTool = async () => ({
			ok: true,
			outputSummary: hugeOutput,
			isError: false,
		});
		try {
			const bashRes = await bashTool.execute("tc-cap-bash", { command: "echo big" });
			const bashText = (bashRes.content[0] as { text: string }).text;
			assert.ok(bashText.length < 24_000, `Expected bash tool output < 24000, got ${bashText.length}`);
			assert.ok(bashText.includes("output truncated by VibeArbor safety cap"));

			const webFetchRes = await webFetchTool.execute("tc-cap-webfetch", {
				url: "https://docs.rs/tokio",
				format: "markdown",
			});
			const webFetchText = (webFetchRes.content[0] as { text: string }).text;
			assert.ok(webFetchText.length < 24_000, `Expected web_fetch tool output < 24000, got ${webFetchText.length}`);
			assert.ok(webFetchText.includes("output truncated by VibeArbor safety cap"));

			const webSearchRes = await webSearchTool.execute("tc-cap-websearch", {
				query: "swift concurrency",
				maxResults: 5,
				provider: "brave",
			});
			const webSearchText = (webSearchRes.content[0] as { text: string }).text;
			assert.ok(webSearchText.length < 24_000, `Expected web_search tool output < 24000, got ${webSearchText.length}`);
			assert.ok(webSearchText.includes("output truncated by VibeArbor safety cap"));

			const readRes = await readTool.execute("tc-cap-read", { path: "big.txt" });
			const readText = (readRes.content[0] as { text: string }).text;
			assert.ok(readText.length < 48_000, `Expected read tool output < 48000, got ${readText.length}`);
			assert.ok(readText.includes("output truncated by VibeArbor safety cap"));
		} finally {
			(runtime.bridge as any).callHostTool = origCallHostTool;
		}
	}
	events.length = 0;

	hydrateVfs({
		dirs: ["/workspace/demo/.git/refs/heads", "/workspace/demo/src"],
		files: {
			"/workspace/demo/.git/HEAD": "ref: refs/heads/feat/m7-3a\n",
			"/workspace/demo/.git/refs/heads/feat/m7-3a": "deadbeef1234567890deadbeef1234567890abcd\n",
			"/workspace/demo/README.md": "# Demo\n",
			"/workspace/demo/src/index.ts": "export const x = 1;\n",
			"/workspace/demo/src/app.ts": "export const app = true;\n",
		},
	});
	handleHostMessage({
		type: "vcs.snapshot",
		snapshot: {
			repoRoot: "/workspace/demo",
			branch: "feat/m7-3a",
			headShortSha: "deadbee",
			dirtyCount: 3,
			stagedCount: 1,
			ahead: 0,
			behind: 0,
			worktrees: [],
			updatedAtMs: Date.now(),
		},
	});
	handleHostMessage({
		type: "providers.sync",
		providers: [
			{
				id: "anthropic-main",
				kind: "anthropic",
				displayName: "Anthropic",
				baseURL: "https://api.anthropic.com",
				defaultModel: "claude-sonnet-4-5",
				models: ["claude-sonnet-4-5", "claude-opus-4-5"],
				isLANEndpoint: false,
				hasKey: true,
			},
		],
		selectedProviderId: "anthropic-main",
	});

	await runtime.startTUI({
		columns: 120,
		rows: 36,
		dark: true,
		worktreeRoot: "/workspace/demo",
	});
	await new Promise(r => setTimeout(r, 150));
	runtime.mode?.shell.host?.presentNow?.();
	await new Promise(r => setTimeout(r, 20));

	const initialPlain = stripAnsi(tuiANSI);
	assert.ok(initialPlain.includes("⎇") && initialPlain.includes("feat/m7-3a"), "Statusline should render git branch with ⎇");
	assert.ok(initialPlain.includes("●") && initialPlain.includes("Sonnet 4.5"), "Statusline should render model name with ●");
	assert.ok(initialPlain.includes("~3") && initialPlain.includes("+1"), "Statusline should render dirty/staged counts");
	assert.ok(initialPlain.includes("context") && (initialPlain.includes("200K") || initialPlain.includes("0.0%")), "Statusline should render context tokens");
	assert.equal(initialPlain.includes("global limits:"), false, "OpenRouter limits must not render without an OpenRouter key");

	// Sync an OpenRouter provider with hasKey: true and verify PastelStatusline renders all 4-5 lines
	const ansiBeforeOpenRouter = tuiANSI.length;
	handleHostMessage({
		type: "providers.sync",
		providers: [
			{
				id: "anthropic-main",
				kind: "anthropic",
				displayName: "Anthropic",
				baseURL: "https://api.anthropic.com",
				defaultModel: "claude-sonnet-4-5",
				models: ["claude-sonnet-4-5", "claude-opus-4-5"],
				isLANEndpoint: false,
				hasKey: true,
			},
			{
				id: "openrouter-main",
				kind: "openRouter",
				displayName: "OpenRouter",
				baseURL: "https://openrouter.ai/api/v1",
				defaultModel: "anthropic/claude-sonnet-4.5",
				models: ["anthropic/claude-sonnet-4.5"],
				isLANEndpoint: false,
				hasKey: true,
			},
		],
		selectedProviderId: "anthropic-main",
	});
	await new Promise(r => setTimeout(r, 80));
	runtime.mode?.shell.host?.presentNow?.();
	await new Promise(r => setTimeout(r, 20));
	const openRouterPlain = stripAnsi(tuiANSI.slice(ansiBeforeOpenRouter));
	assert.ok(openRouterPlain.includes("global limits: weekly"), `Expected 'global limits: weekly', got: ${openRouterPlain}`);
	assert.ok(openRouterPlain.includes("monthly"), `Expected 'monthly' guardrail line, got: ${openRouterPlain}`);
	const widgetEntry = runtime.mode!.hud.widgets.below().find((w: any) => w.key === "openrouter-statusline");
	assert.ok(widgetEntry && Array.isArray(widgetEntry.content) && widgetEntry.content.length >= 5, "PastelStatusline widget should have 5 lines with OpenRouter guardrails");
	const widgetPlainLines = (widgetEntry.content as string[]).map(stripAnsi);
	assert.ok(widgetPlainLines[0].includes("⎇") && widgetPlainLines[0].includes("feat/m7-3a"));
	assert.ok(widgetPlainLines[1].includes("●") && widgetPlainLines[1].includes("Sonnet 4.5"));
	assert.ok(widgetPlainLines[2].includes("context"));
	assert.ok(widgetPlainLines[3].includes("global limits: weekly"));
	assert.ok(widgetPlainLines[4].includes("monthly"));

	// AgentSession prompt -> tool loop -> real costUsd usage_update
	const promptRes = await runtime.sendPrompt({
		prompt: "Read README",
		providerId: "anthropic-main",
		modelId: "claude-sonnet-4-5",
		worktreeRoot: "/workspace/demo",
	});
	assert.equal(promptRes.error, null);
	assert.ok(promptRes.text.includes("Hello from real oh-my-pi InteractiveMode!"));
	assert.ok(events.some(e => e.type === "agent.event" && e.eventType === "tool_start"), "Expected tool_start event");
	assert.ok(events.some(e => e.type === "agent.event" && e.eventType === "tool_end"), "Expected tool_end event");
	const usageEv = events.find(e => e.type === "agent.event" && e.eventType === "usage_update") as any;
	assert.ok(usageEv && usageEv.usage?.costUsd > 0, `Expected usage_update with costUsd > 0, got ${JSON.stringify(usageEv)}`);
	assert.ok(events.some(e => e.type === "agent.event" && e.eventType === "model_changed"), "Expected model_changed event");

	// @file Tab completion in real InteractiveMode Composer
	runtime.sendTUIInput("@src/i");
	await new Promise(r => setTimeout(r, 80));
	runtime.sendTUIInput("\t");
	await new Promise(r => setTimeout(r, 80));
	assert.ok(runtime.tui.draft().startsWith("@src/index.ts"), `Expected @src/index.ts completion, got ${JSON.stringify(runtime.tui.draft())}`);
	runtime.sendTUIInput("\x15");

	// Verify slash commands & iPadOS unavailable notices
	const runSlash = async (cmd: string): Promise<string> => {
		const before = tuiANSI.length;
		runtime.sendTUIInput(`${cmd}\r`);
		await new Promise(r => setTimeout(r, 90));
		const diff = stripAnsi(tuiANSI.slice(before)).replace(/\s+/g, " ").trim();
		if (runtime.mode?.shell.overlays.open()) {
			runtime.sendTUIInput("\x1b");
			await new Promise(r => setTimeout(r, 50));
		}
		return diff;
	};

	const helpOut = await runSlash("/help");
	assert.ok(helpOut.includes("Commands:"), `Expected /help output, got: ${helpOut}`);
	await runSlash("/usage");
	await runSlash("/context");
	const statsOut = await runSlash("/stats");
	assert.ok(
		statsOut.includes("Dashboard available at: http://127.0.0.1:3847/#/overview?range=24h"),
		`Expected /stats output, got: ${statsOut}`,
	);
	await runSlash("/model");
	await runSlash("/effort");
	await runSlash("/mcp");
	await runSlash("/agents");
	await runSlash("/skills");
	const gitOut = await runSlash("/git");
	assert.ok(gitOut.includes("feat/m7-3a"), `Expected /git output with branch, got: ${gitOut}`);
	await runSlash("/compact");
	const themeOut = await runSlash("/theme");
	assert.ok(themeOut.includes("Theme switched"), `Expected /theme output, got: ${themeOut}`);
	const sshOut = await runSlash("/ssh");
	assert.ok(sshOut.includes("unavailable on iPadOS"), `Expected iPadOS unavailable notice for /ssh, got: ${sshOut}`);

	// Dual-surface permission sync: Swift resolvePermission AND Shift+A/S/D shortcuts
	events.length = 0;
	const uiConfirmPromise = runtime.mode!.showHookConfirm("Run bash", "Allow npm test?");
	await new Promise(r => setTimeout(r, 40));
	const permReq = events.find(e => e.type === "agent.event" && e.eventType === "permission_request") as any;
	assert.ok(permReq?.permissionId, "Expected permission_request with UUID permissionId");
	assert.equal(runtime.resolvePermission(permReq.permissionId, "allowOnce"), true);
	assert.equal(await uiConfirmPromise, true);
	assert.ok(
		events.some(e => e.type === "agent.event" && e.eventType === "permission_resolved" && e.permissionId === permReq.permissionId && e.decision === "allowOnce"),
		"Expected permission_resolved event",
	);
	assert.equal(
		events.some(e => e.type === "tui.permission"),
		false,
		"#runDualConfirm (TUI-originated permission) must NOT emit unscoped tui.permission",
	);

	// Verify Shift+S / Shift+A / Shift+D permission shortcuts on ApprovalDialog
	for (const [key, expected] of [["S", "allowSession"], ["A", "allowOnce"], ["D", "deny"]] as const) {
		events.length = 0;
		runtime.setPermissionState("bash: confirm");
		runtime.sendTUIInput(key);
		await new Promise(r => setTimeout(r, 30));
		const reply = events.find(e => e.type === "tui.permission");
		assert.equal(reply?.decision, expected, `Expected '${key}' -> '${expected}'`);
		assert.ok(typeof reply?.permissionId === "string" && reply.permissionId.length > 0, "Swift-originated tui.permission must include permissionId");
		assert.equal(runtime.tui.permissionText(), null);
	}

	// Verify ApprovalDialog focus, arming, choices, and iPadOS keyboard approval:
	// Enter -> allowOnce, ↓+Enter -> allowSession, Ctrl+J -> allowOnce, Esc -> deny
	for (const [keys, expected] of [
		[["\r"], "allowOnce"],
		[["\x1b[B", "\r"], "allowSession"],
		[["\n"], "allowOnce"],
		[["\x1b"], "deny"],
	] as const) {
		events.length = 0;
		runtime.setPermissionState("bash: confirm command");
		await new Promise(r => setTimeout(r, 20));
		assert.notEqual(
			runtime.mode!.shell.surface.focused(),
			runtime.mode!.composer.field,
			"ApprovalDialog must take focus away from composer.field",
		);
		for (const k of keys) {
			runtime.sendTUIInput(k);
			await new Promise(r => setTimeout(r, 20));
		}
		const reply = events.find(e => e.type === "tui.permission");
		assert.equal(reply?.decision, expected, `Expected ${JSON.stringify(keys)} -> '${expected}'`);
		assert.equal(runtime.tui.permissionText(), null);
		assert.equal(
			runtime.mode!.shell.surface.focused(),
			runtime.mode!.composer.field,
			"Dismissing ApprovalDialog must restore focus to composer.field",
		);
	}

	// Graceful exit via Ctrl+D flushes VFS writes, tears down AgentSession (no auto-resume), and allows fresh TUI reopen
	const sessionBeforeExit = runtime.session!;
	runtime.sendTUIInput("\x04");
	await new Promise(r => setTimeout(r, 120));
	assert.equal(tuiExited, true, "Expected Ctrl+D to emit tui.exit");
	assert.equal(runtime.status().tuiRunning, false);
	assert.equal(runtime.session, null, "Ctrl+D must tear down AgentSession to prevent auto-resume");
	assert.equal(sessionBeforeExit.isDisposed, true, "AgentSession must be disposed on Ctrl+D");

	// Reopen TUI with a fresh isolated session and exit via /exit
	tuiExited = false;
	await runtime.startTUI({ columns: 100, rows: 30, dark: true, worktreeRoot: "/workspace/demo" });
	await new Promise(r => setTimeout(r, 80));
	assert.equal(runtime.status().tuiRunning, true);
	const reopenedSession = runtime.session!;
	assert.notEqual(reopenedSession, sessionBeforeExit, "Reopened TUI must create a fresh AgentSession");
	assert.equal(reopenedSession.messages.length, 0);
	runtime.sendTUIInput("/exit\r");
	for (let i = 0; i < 20 && !tuiExited; i++) {
		await new Promise(r => setTimeout(r, 25));
	}
	assert.equal(tuiExited, true, "Expected /exit to emit tui.exit");
	assert.equal(reopenedSession.isDisposed, true, "AgentSession must be disposed on /exit");

	// Concurrent stopTUI(true) calls must serialize cleanly and emit tui.exit once
	await runtime.startTUI({ columns: 100, rows: 30, dark: true, worktreeRoot: "/workspace/demo" });
	await new Promise(r => setTimeout(r, 80));
	const belowWidgetsSignal = runtime.mode!.hud.widgets.below;
	assert.ok(
		belowWidgetsSignal().some((w: any) => w.key === "openrouter-statusline"),
		"Expected openrouter-statusline widget while TUI is active",
	);
	events.length = 0;
	await Promise.all([runtime.stopTUI(true), runtime.stopTUI(true)]);
	assert.equal(events.filter(e => e.type === "tui.exit").length, 1, "Concurrent stopTUI(true) must emit tui.exit only once");
	assert.equal(runtime.status().tuiRunning, false);
	assert.equal(
		belowWidgetsSignal().some((w: any) => w.key === "openrouter-statusline"),
		false,
		"Expected openrouter-statusline widget to be removed on stopTUI",
	);
	await runtime.flushVfsWrites();

	console.log(
		`[5/5] InteractiveMode + AppFrame + statusline + slash commands + @file<Tab> + dual-surface permissions + Ctrl+D/exit OK (ansiBytes=${tuiANSI.length})`,
	);
}

// 6. M11 Runtime Sync: modelOverrides, enabledModels, modelProviderOrder,
//    PastelStatuslineController presets + editable OpenRouter guardrails,
//    omp.configSync / runtime.hydrate ompConfig, CostGate 0/null guard, getEffectiveConfig(), resetForTest().
{
	resetVfsForTest();
	resetVcsForTest();
	modelRegistryShim.resetForTest();

	// 6a. ModelRegistryShim: modelOverrides (exact, wildcard, provider.kind fallback), enabledModels, modelProviderOrder, resetForTest
	{
		const shim = new ModelRegistryShim(new HostBridge(() => {}));
		shim.syncProviders({
			providers: [
				{
					id: "anthropic-main",
					kind: "anthropic",
					displayName: "Anthropic",
					baseURL: "https://api.anthropic.com",
					defaultModel: "claude-sonnet-4-5",
					models: ["claude-sonnet-4-5", "claude-opus-4-5"],
					isLANEndpoint: false,
					hasKey: true,
				},
				{
					id: "openai-main",
					kind: "openai",
					displayName: "OpenAI",
					baseURL: "https://api.openai.com/v1",
					defaultModel: "gpt-4o",
					models: ["gpt-4o", "o3-mini"],
					isLANEndpoint: false,
					hasKey: true,
				},
				{
					id: "openrouter-main",
					kind: "openRouter",
					displayName: "OpenRouter",
					baseURL: "https://openrouter.ai/api/v1",
					defaultModel: "anthropic/claude-sonnet-4.5",
					models: ["anthropic/claude-sonnet-4.5", "deepseek/deepseek-chat"],
					isLANEndpoint: false,
					hasKey: true,
				},
			],
			selectedProviderId: "anthropic-main",
			selectedModelId: "claude-sonnet-4-5",
		});

		shim.applyModelConfig({
			modelOverrides: {
				// provider.kind fallback + wildcard pattern
				openrouter: {
					"*": {
						contextWindow: 512_000,
						reasoning: true,
						cost: { input: 1.5, output: 6.0 },
					},
					"anthropic/*": {
						maxTokens: 16_384,
						cacheReadCostPerMillion: 0.15,
					},
				},
				// exact provider.id + exact modelId
				"anthropic-main": {
					"claude-sonnet-4-5": {
						contextWindow: 1_048_576,
						maxTokens: 32_768,
						reasoning: true,
						cost: { input: 3.0, output: 15.0, cacheRead: 0.3, cacheWrite: 3.75 },
					},
				},
				// invalid values must be ignored safely
				"openai-main": {
					"gpt-4o": {
						contextWindow: -100,
						maxTokens: 0,
						cost: { input: -5 },
					},
				},
			},
			enabledModels: ["  openai-main/gpt-4o  ", "ANTHROPIC/claude-sonnet-4.5"],
			modelProviderOrder: ["openrouter", "openai-main"],
			modelRoles: { default: "anthropic-main/claude-sonnet-4-5", smol: "openai-main/gpt-4o" },
		});

		// Immediate re-application to getSelectedModel()
		const selected = shim.getSelectedModel()!;
		assert.equal(selected.id, "claude-sonnet-4-5");
		assert.equal(selected.contextWindow, 1_048_576);
		assert.equal(selected.maxTokens, 32_768);
		assert.equal(selected.reasoning, true);
		assert.deepEqual(selected.cost, { input: 3.0, output: 15.0, cacheRead: 0.3, cacheWrite: 3.75 });

		// provider.kind + wildcard fallback on openrouter-main
		const orClaude = shim.findModel("openrouter-main", "anthropic/claude-sonnet-4.5")!;
		assert.equal(orClaude.contextWindow, 512_000);
		assert.equal(orClaude.maxTokens, 16_384);
		assert.equal(orClaude.reasoning, true);
		assert.equal(orClaude.cost.input, 1.5);
		assert.equal(orClaude.cost.output, 6.0);
		assert.equal(orClaude.cost.cacheRead, 0.15);

		// Invalid negative/zero overrides ignored
		const gpt4o = shim.findModel("openai-main", "gpt-4o")!;
		assert.ok(gpt4o.contextWindow > 0, "Invalid negative contextWindow must be ignored");
		assert.ok(gpt4o.maxTokens > 0, "Invalid zero maxTokens must be ignored");
		assert.ok(gpt4o.cost.input >= 0, "Invalid negative cost must be ignored");

		// modelProviderOrder sorting (openrouter first, openai-main second, unlisted anthropic-main preserved after)
		assert.deepEqual(
			shim.getProviders().map(p => p.id),
			["openrouter-main", "openai-main", "anthropic-main"],
		);

		// enabledModels filter (case-insensitive trim safe; always keeps currently selected model!)
		const availableIds = shim.getAvailableModels().map(m => `${m.provider}/${m.id}`);
		assert.ok(availableIds.includes("anthropic-main/claude-sonnet-4-5"), "Currently selected model must always remain available");
		assert.ok(availableIds.includes("openai-main/gpt-4o"), "Matched enabledModel must remain available");
		assert.ok(availableIds.includes("openrouter-main/anthropic/claude-sonnet-4.5"), "Kind-prefixed enabledModel must remain available");
		assert.equal(availableIds.includes("anthropic-main/claude-opus-4-5"), false, "Unlisted model must be filtered out");
		assert.equal(availableIds.includes("openai-main/o3-mini"), false, "Unlisted model must be filtered out");

		assert.deepEqual(shim.getModelRoles(), { default: "anthropic-main/claude-sonnet-4-5", smol: "openai-main/gpt-4o" });
		assert.deepEqual(shim.getEnabledModels(), ["openai-main/gpt-4o", "ANTHROPIC/claude-sonnet-4.5"]);
		assert.deepEqual(shim.getModelProviderOrder(), ["openrouter", "openai-main"]);
		assert.equal(shim.getAppliedOverrides()["anthropic-main"]?.["claude-sonnet-4-5"]?.contextWindow, 1_048_576);

		// provider.id overrides provider.kind on the same provider
		shim.applyModelConfig({
			modelOverrides: {
				openrouter: {
					"anthropic/claude-sonnet-4.5": { contextWindow: 512_000, maxTokens: 8_192, reasoning: false },
				},
				"openrouter-main": {
					"anthropic/claude-sonnet-4.5": { contextWindow: 900_000, reasoning: true },
				},
			},
		});
		const overriddenById = shim.findModel("openrouter-main", "anthropic/claude-sonnet-4.5")!;
		assert.equal(overriddenById.contextWindow, 900_000, "provider.id override must take precedence over provider.kind");
		assert.equal(overriddenById.maxTokens, 8_192, "Unset field on provider.id override must inherit provider.kind value");
		assert.equal(overriddenById.reasoning, true, "provider.id reasoning must override provider.kind");

		// Pathological multi-* wildcard pattern must finish instantaneously without ReDoS backtracking
		const pathologicalPattern = "*a*a*a*a*a*a*a*a*a*a*a*a*b";
		const pathologicalModel = "a".repeat(80) + "c";
		const t0 = performance.now();
		shim.applyModelConfig({
			modelOverrides: {
				"anthropic-main": {
					[pathologicalPattern]: { contextWindow: 777_000 },
				},
			},
			enabledModels: [pathologicalPattern, "anthropic-main/claude-sonnet-4-5"],
		});
		const pathologicalRes = shim.findModel("anthropic-main", pathologicalModel);
		const elapsedMs = performance.now() - t0;
		assert.ok(elapsedMs < 50, `Pathological multi-* wildcard took too long (${elapsedMs.toFixed(2)}ms)`);
		assert.notEqual(pathologicalRes?.contextWindow, 777_000);

		// resetForTest clears M11 state cleanly
		shim.resetForTest();
		assert.deepEqual(shim.getAppliedOverrides(), {});
		assert.deepEqual(shim.getModelRoles(), {});
		assert.deepEqual(shim.getEnabledModels(), []);
		assert.deepEqual(shim.getModelProviderOrder(), []);
		assert.deepEqual(shim.getProviders(), []);
	}

	// 6b. PastelStatuslineController presets & editable OpenRouter guardrails
	{
		modelRegistryShim.resetForTest();
		resetVcsForTest();
		const widgetUpdates: Array<{ key: string; content: string[] | undefined }> = [];
		let onChangedCount = 0;

		const bridge = new HostBridge(msg => {
			if (msg.type === "openrouter.keyInfo") {
				const requestId = String(msg.requestId);
				queueMicrotask(() => {
					bridge.receive({
						type: "openrouter.keyInfoResult",
						requestId,
						ok: true,
						status: 200,
						json: JSON.stringify({
							data: {
								budgets: [
									{
										scope: "guardrail",
										guardrail_id: "gr-weekly",
										limit_usd: 25,
										spend_usd: 4.5,
										reset_interval: "weekly",
										resets_at: "2027-01-04T00:00:00.000Z",
									},
								],
							},
						}),
						error: null,
					});
				});
			}
		});
		modelRegistryShim.setBridge(bridge);
		bridge.receive({
			type: "providers.sync",
			providers: [
				{
					id: "openrouter-main",
					kind: "openRouter",
					displayName: "OpenRouter",
					baseURL: "https://openrouter.ai/api/v1",
					defaultModel: "anthropic/claude-sonnet-4.5",
					models: ["anthropic/claude-sonnet-4.5"],
					isLANEndpoint: false,
					hasKey: true,
				},
			],
			selectedProviderId: "openrouter-main",
			selectedModelId: "anthropic/claude-sonnet-4.5",
		});
		handleHostMessage({
			type: "vcs.snapshot",
			snapshot: {
				repoRoot: "/workspace/m11",
				branch: "feat/m11-sync",
				headShortSha: "abc1234",
				dirtyCount: 1,
				stagedCount: 0,
				ahead: 0,
				behind: 0,
				worktrees: [],
				updatedAtMs: Date.now(),
			},
		});

		const statusline = new PastelStatuslineController({
			bridge,
			getSession: () => null,
			getSessionManager: () =>
				({
					getUsageStatistics: () => ({ input: 1000, output: 200, cacheRead: 0, cacheWrite: 0, cost: 1.25 }),
				}) as any,
			getSettings: () => null,
			getSessionModes: () => undefined,
			getModel: () => modelRegistryShim.getSelectedModel() as any,
			getWorktreeRoot: () => "/workspace/m11",
			setWidget: (key, content) => {
				widgetUpdates.push({ key, content });
			},
			onChanged: () => {
				onChangedCount += 1;
			},
			columns: 100,
		});

		statusline.start();
		await new Promise(r => setTimeout(r, 40));

		// pastelOpenRouter with weekly override (keeps live OpenRouter spend 4.5$) & monthly override (falls back to session cost 1.25$)
		statusline.configure({
			enabled: true,
			preset: "pastelOpenRouter",
			openRouterWeeklyLimitUSD: 50,
			openRouterMonthlyLimitUSD: 120,
		});
		const pastelLines = statusline.getLastRenderedLines();
		assert.ok(pastelLines.length >= 5, `Expected >=5 pastel lines with weekly+monthly limits, got ${pastelLines.length}`);
		const pastelJoined = pastelLines.join("\n");
		assert.ok(pastelJoined.includes("4.5$ / 50"), `Expected overridden weekly limit preserving 4.5$ live spend, got:\n${pastelJoined}`);
		assert.ok(pastelJoined.includes("1.25$ / 120"), `Expected monthly limit with 1.25$ session cost fallback, got:\n${pastelJoined}`);

		// compactIPadSplit: 2 lines
		statusline.configure({ preset: "compactIPadSplit" });
		const compactLines = statusline.getLastRenderedLines();
		assert.equal(compactLines.length, 2, `Expected 2 lines for compactIPadSplit, got ${compactLines.length}`);
		assert.ok(compactLines[0].includes("⎇") && compactLines[0].includes("feat/m11-sync") && compactLines[0].includes("●"));
		assert.ok(compactLines[1].includes("ctx") && compactLines[1].includes("%") && compactLines[1].includes("$1.25"));

		// minimal: 1 line
		statusline.configure({ preset: "minimal" });
		const minimalLines = statusline.getLastRenderedLines();
		assert.equal(minimalLines.length, 1, `Expected 1 line for minimal, got ${minimalLines.length}`);
		assert.ok(minimalLines[0].includes("⎇") && minimalLines[0].includes("●") && minimalLines[0].includes("ctx") && minimalLines[0].includes("$1.25"));

		// hidden: 0 lines & cleared widget
		const changedBeforeHide = onChangedCount;
		statusline.configure({ preset: "hidden" });
		assert.deepEqual(statusline.getLastRenderedLines(), []);
		assert.equal(widgetUpdates.at(-1)?.content, undefined, "hidden preset must clear widget with undefined");
		assert.ok(onChangedCount > changedBeforeHide, "hidden transition must invoke onChanged()");

		// enabled: false also keeps widget cleared
		statusline.configure({ enabled: false, preset: "minimal" });
		assert.deepEqual(statusline.getLastRenderedLines(), []);
		assert.equal(widgetUpdates.at(-1)?.content, undefined);

		statusline.dispose();

		// Light-mode vs Dark-mode ANSI-256 palette switching via isDark callback
		let statuslineDark = true;
		const themeWidgetUpdates: Array<{ key: string; content: string[] | undefined }> = [];
		const themedStatusline = new PastelStatuslineController({
			bridge,
			getSession: () => null,
			getSessionManager: () =>
				({
					getUsageStatistics: () => ({ input: 500, output: 100, cacheRead: 0, cacheWrite: 0, cost: 0.42 }),
				}) as any,
			getSettings: () => null,
			getSessionModes: () => undefined,
			getModel: () => modelRegistryShim.getSelectedModel() as any,
			getWorktreeRoot: () => "/workspace/m11",
			setWidget: (key, content) => {
				themeWidgetUpdates.push({ key, content });
			},
			onChanged: () => {},
			columns: 100,
			isDark: () => statuslineDark,
		});
		themedStatusline.configure({ enabled: true, preset: "compactIPadSplit" });
		themedStatusline.start();
		const darkAnsi = (themeWidgetUpdates.at(-1)?.content ?? []).join("\n");
		assert.ok(darkAnsi.includes("\x1b[38;5;218m"), `Expected dark pink (218) in dark mode, got: ${JSON.stringify(darkAnsi)}`);
		assert.ok(darkAnsi.includes("\x1b[38;5;240m"), `Expected dark track (240) in dark mode, got: ${JSON.stringify(darkAnsi)}`);

		statuslineDark = false;
		themedStatusline.refresh(true);
		const lightAnsi = (themeWidgetUpdates.at(-1)?.content ?? []).join("\n");
		assert.ok(lightAnsi.includes("\x1b[38;5;162m"), `Expected light pink (162) in light mode, got: ${JSON.stringify(lightAnsi)}`);
		assert.ok(lightAnsi.includes("\x1b[38;5;252m"), `Expected light track (252) in light mode, got: ${JSON.stringify(lightAnsi)}`);
		assert.ok(!lightAnsi.includes("\x1b[38;5;218m"), "Light mode must not emit dark-pastel 218");
		themedStatusline.dispose();

		// NaN / negative inputs in stream usage, session stats, contextUsage, and OpenRouter keyInfo must never produce "NaN%" or negative amounts
		let returnRejectedKeyInfo = false;
		let holdLoading = true;
		const nanBridge = new HostBridge(msg => {
			if (msg.type === "openrouter.keyInfo" && !holdLoading) {
				const requestId = String(msg.requestId);
				queueMicrotask(() => {
					nanBridge.receive({
						type: "openrouter.keyInfoResult",
						requestId,
						ok: !returnRejectedKeyInfo,
						status: returnRejectedKeyInfo ? 401 : 200,
						json: returnRejectedKeyInfo
							? ""
							: JSON.stringify({
									data: {
										limit: -10,
										usage: Number.NaN,
										budgets: [
											{ scope: "guardrail", guardrail_id: "bad", limit_usd: -5, spend_usd: -2, reset_interval: "weekly" },
										],
									},
								}),
						error: returnRejectedKeyInfo ? "Unauthorized" : null,
					});
				});
			}
		});
		modelRegistryShim.setBridge(nanBridge);
		nanBridge.receive({
			type: "providers.sync",
			providers: [
				{
					id: "openrouter-main",
					kind: "openRouter",
					displayName: "OpenRouter",
					baseURL: "https://openrouter.ai/api/v1",
					defaultModel: "anthropic/claude-sonnet-4.5",
					models: ["anthropic/claude-sonnet-4.5"],
					isLANEndpoint: false,
					hasKey: true,
				},
			],
			selectedProviderId: "openrouter-main",
			selectedModelId: "anthropic/claude-sonnet-4.5",
		});

		const nanStatusline = new PastelStatuslineController({
			bridge: nanBridge,
			getSession: () =>
				({
					getContextUsage: () => ({ tokens: -50, contextWindow: Number.NaN, percent: Number.NaN }),
				}) as any,
			getSessionManager: () =>
				({
					getUsageStatistics: () => ({ input: Number.NaN, output: -10, cacheRead: Number.NaN, cacheWrite: 0, cost: -5 }),
				}) as any,
			getSettings: () => null,
			getSessionModes: () => undefined,
			getModel: () => modelRegistryShim.getSelectedModel() as any,
			getWorktreeRoot: () => "/workspace/m11",
			setWidget: () => {},
			onChanged: () => {},
			columns: 100,
		});

		// While keyInfo stays "loading", configured weekly/monthly overrides still render cleanly with 0 fallback spend
		nanStatusline.configure({
			enabled: true,
			preset: "pastelOpenRouter",
			openRouterWeeklyLimitUSD: 30,
			openRouterMonthlyLimitUSD: 90,
		});
		nanStatusline.start();
		nanStatusline.recordStreamUsage({
			streamId: "s-nan",
			provider: "openrouter-main",
			modelId: "anthropic/claude-sonnet-4.5",
			usage: {
				input: Number.NaN,
				output: -5,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: Number.NaN,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: Number.NaN },
			},
		});
		// Valid positive cost after NaN must NOT be poisoned by NaN
		nanStatusline.recordStreamUsage({
			streamId: "s-ok",
			provider: "openrouter-main",
			modelId: "anthropic/claude-sonnet-4.5",
			usage: {
				input: 100,
				output: 50,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 150,
				cost: { input: 0.5, output: 1.0, cacheRead: 0, cacheWrite: 0, total: 1.5 },
			},
		});
		const loadingJoined = nanStatusline.getLastRenderedLines().join("\n");
		assert.equal(loadingJoined.includes("NaN"), false, `Statusline must not emit NaN:\n${loadingJoined}`);
		assert.equal(loadingJoined.includes("$-"), false, `Statusline must not emit negative USD:\n${loadingJoined}`);
		assert.equal(loadingJoined.includes("-5$"), false, `Statusline must not emit negative amount:\n${loadingJoined}`);
		assert.ok(loadingJoined.includes("0.0%"), `Expected sanitized 0.0% context, got:\n${loadingJoined}`);
		assert.ok(loadingJoined.includes("$1.50"), `Expected unpoisoned $1.50 stream cost, got:\n${loadingJoined}`);
		assert.ok(loadingJoined.includes("1.5$ / 30"), `Expected weekly limit during loading state, got:\n${loadingJoined}`);
		assert.ok(loadingJoined.includes("1.5$ / 90"), `Expected monthly limit during loading state, got:\n${loadingJoined}`);

		// When openRouter.keyInfo returns ok: false (401), editable weekly/monthly limits still merge cleanly
		holdLoading = false;
		returnRejectedKeyInfo = true;
		await nanBridge.fetchOpenRouterKeyInfo();
		nanStatusline.notifyTurnEnded();
		await new Promise(r => setTimeout(r, 40));
		const errJoined = nanStatusline.getLastRenderedLines().join("\n");
		assert.ok(errJoined.includes("1.5$ / 30"), `Expected weekly limit even on 401 keyInfo error, got:\n${errJoined}`);
		assert.ok(errJoined.includes("1.5$ / 90"), `Expected monthly limit even on 401 keyInfo error, got:\n${errJoined}`);

		// retryLimitIfErrored() recovers cleanly once openrouter.keyInfo succeeds again
		returnRejectedKeyInfo = false;
		nanStatusline.retryLimitIfErrored();
		await new Promise(r => setTimeout(r, 40));
		const recoveredJoined = nanStatusline.getLastRenderedLines().join("\n");
		assert.ok(
			!recoveredJoined.includes("key rejected"),
			`Expected retryLimitIfErrored() to clear previous error state, got:\n${recoveredJoined}`,
		);

		nanStatusline.dispose();
		modelRegistryShim.resetForTest();
	}

	// 6c. Full runtime omp.configSync + runtime.hydrate ompConfig + CostGate 0/null safety + reloadDiscovery + getEffectiveConfig
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();

		const events: Array<Record<string, unknown>> = [];
		let emitStreamUsage = false;
		const runtime = new OmpAgentRuntime({
			dark: true,
			columns: 110,
			rows: 32,
			transport: (msg: Record<string, unknown>) => {
				events.push(msg);
				if (msg.type === "llm.streamStart") {
					const streamId = String(msg.streamId);
					queueMicrotask(() => {
						if (emitStreamUsage) {
							handleHostMessage({
								type: "llm.streamUsage",
								streamId,
								usage: { inputTokens: 100_000, outputTokens: 10_000, cacheReadTokens: 0, cacheWriteTokens: 0 },
							});
						}
						handleHostMessage({ type: "llm.streamDelta", streamId, delta: "CostGate safe!" });
						handleHostMessage({ type: "llm.streamDone", streamId });
					});
				}
			},
		});
		setDefaultHostBridge(runtime.bridge);

		// Hydrate workspace + pre-session ompConfig via runtime.hydrate
		hydrateVfs({
			dirs: ["/workspace/m11-proj/.omp/skills", "/workspace/.omp/agent"],
			files: {
				"/workspace/m11-proj/README.md": "# M11\n",
			},
		});
		setVfsRootAliases({ worktreeRoot: "/workspace/m11-proj", ompConfigRoot: "/workspace/.omp" });
		handleHostMessage({
			type: "runtime.hydrate",
			providers: {
				providers: [
					{
						id: "anthropic-main",
						kind: "anthropic",
						displayName: "Anthropic",
						baseURL: "https://api.anthropic.com",
						defaultModel: "claude-sonnet-4-5",
						models: ["claude-sonnet-4-5", "claude-opus-4-5"],
						isLANEndpoint: false,
						hasKey: true,
					},
					{
						id: "openrouter-main",
						kind: "openRouter",
						displayName: "OpenRouter",
						baseURL: "https://openrouter.ai/api/v1",
						defaultModel: "anthropic/claude-sonnet-4.5",
						models: ["anthropic/claude-sonnet-4.5"],
						isLANEndpoint: false,
						hasKey: true,
					},
				],
				selectedProviderId: "anthropic-main",
				selectedModelId: "claude-sonnet-4-5",
			},
			ompConfig: {
				hideThinkingBlock: true,
				composerShape: "claude",
				symbolPreset: "ascii",
				darkTheme: "dark",
				lightTheme: "light",
				sessionWarnCost: 0,
				sessionMaxCost: 0,
				statusline: {
					enabled: true,
					preset: "compactIPadSplit",
					openRouterWeeklyLimitUSD: 40,
					openRouterMonthlyLimitUSD: 150,
				},
			},
		});

		await runtime.init(wasmBytes);
		await runtime.startTUI({ columns: 110, rows: 32, dark: true, worktreeRoot: "/workspace/m11-proj" });
		await new Promise(r => setTimeout(r, 40));

		// Pre-session hydrated ompConfig must be active immediately on session + TUI
		let eff = runtime.getEffectiveConfig();
		assert.equal(eff.hideThinkingBlock, true);
		assert.equal(runtime.mode?.hideThinkingBlock, true);
		assert.equal(eff.composerShape, "claude");
		assert.equal(eff.symbolPreset, "ascii");
		assert.equal(eff.darkTheme, "dark");
		assert.equal(eff.lightTheme, "light");
		assert.equal(eff.warnCost, null, "sessionWarnCost=0 must normalize to null");
		assert.equal(eff.maxCost, null, "sessionMaxCost=0 must normalize to null");
		assert.equal(eff.statuslinePreset, "compactIPadSplit");
		assert.equal(eff.statuslineLines.length, 2);

		// Verify CostGate is NOT blocking at cap=0 (sendPrompt succeeds)
		const promptRes = await runtime.sendPrompt({
			prompt: "ping",
			providerId: "anthropic-main",
			modelId: "claude-sonnet-4-5",
			worktreeRoot: "/workspace/m11-proj",
		});
		assert.equal(promptRes.error, null, "CostGate must not reject prompt when sessionMaxCost was 0/null");
		assert.equal(promptRes.text, "CostGate safe!");

		// Add a skill under agent/skills and dispatch live omp.configSync with reloadDiscovery=true + positive cost caps + overrides
		hydrateVfs({
			dirs: ["/workspace/.omp/agent/skills/m11-check"],
			files: {
				"/workspace/.omp/agent/skills/m11-check/SKILL.md":
					"---\nname: m11-check\ndescription: Verify M11 discovery reload\n---\nCheck M11.\n",
			},
		});
		const skillsBefore = runtime.getEffectiveConfig().skillCount;

		handleHostMessage({
			type: "omp.configSync",
			modelRoles: { default: "anthropic-main/claude-sonnet-4-5", smol: "openrouter-main/anthropic/claude-sonnet-4.5" },
			enabledModels: ["anthropic-main/claude-sonnet-4-5"],
			modelProviderOrder: ["openrouter-main", "anthropic-main"],
			modelOverrides: {
				"anthropic-main": {
					"claude-sonnet-4-5": {
						contextWindow: 1_048_576,
						maxTokens: 32_768,
						reasoning: true,
						cost: { input: 2.5, output: 10 },
					},
				},
			},
			compactionModelThresholds: {
				"anthropic-main/claude-sonnet-4-5": "200000",
				"openrouter-main/*": "80%",
			},
			darkTheme: "titanium",
			lightTheme: "light",
			composerShape: "invalid-shape",
			symbolPreset: "nerd",
			hideThinkingBlock: false,
			sessionWarnCost: 5.5,
			sessionMaxCost: 20,
			agentSoftRequestBudget: { "software-architect": 120 },
			disabledAgents: ["scout"],
			statusline: {
				enabled: true,
				preset: "minimal",
				openRouterWeeklyLimitUSD: 60,
				openRouterMonthlyLimitUSD: null,
			},
			reloadDiscovery: true,
		});
		await new Promise(r => setTimeout(r, 80));

		eff = runtime.getEffectiveConfig();
		assert.equal(eff.hideThinkingBlock, false);
		assert.equal(runtime.mode?.hideThinkingBlock, false);
		assert.equal(eff.composerShape, "claude", "invalid composerShape must be ignored");
		assert.equal(eff.symbolPreset, "nerd");

		handleHostMessage({
			type: "omp.configSync",
			composerShape: "band",
		});
		await new Promise(r => setTimeout(r, 40));
		eff = runtime.getEffectiveConfig();
		assert.equal(eff.composerShape, "band");
		assert.equal(eff.darkTheme, "titanium");
		assert.equal(eff.warnCost, 5.5);
		assert.equal(eff.maxCost, 20);
		assert.deepEqual(eff.modelRoles, {
			default: "anthropic-main/claude-sonnet-4-5",
			smol: "openrouter-main/anthropic/claude-sonnet-4.5",
		});
		assert.deepEqual(eff.enabledModels, ["anthropic-main/claude-sonnet-4-5"]);
		assert.deepEqual(eff.modelProviderOrder, ["openrouter-main", "anthropic-main"]);
		assert.deepEqual(eff.compactionModelThresholds, {
			"anthropic-main/claude-sonnet-4-5": 200_000,
			"openrouter-main/*": "80%",
		});
		assert.deepEqual(eff.agentSoftRequestBudget, { "software-architect": 120 });
		assert.deepEqual(eff.disabledAgents, ["scout"]);
		assert.equal(eff.selectedModelContextWindow, 1_048_576);
		assert.equal(runtime.session?.model?.contextWindow, 1_048_576);
		assert.equal(runtime.agent?.state.model?.contextWindow, 1_048_576);
		assert.equal(eff.statuslinePreset, "minimal");
		assert.equal(eff.openRouterWeeklyLimitUSD, 60);
		assert.equal(eff.openRouterMonthlyLimitUSD, null);
		assert.equal(eff.statuslineLines.length, 1);
		assert.ok(eff.skillCount > skillsBefore, `Expected skillCount (${eff.skillCount}) > ${skillsBefore} after reloadDiscovery=true`);
		assert.equal(runtime.session?.skills.length, eff.skillCount, "AgentSession.skills must match runtime.skills after reloadDiscovery");

		// Positive sessionMaxCost: record real usage > cap and verify CostGate ACTUALLY blocks the next prompt!
		emitStreamUsage = true;
		const pricedPromptRes = await runtime.sendPrompt({
			prompt: "spend budget",
			providerId: "anthropic-main",
			modelId: "claude-sonnet-4-5",
			worktreeRoot: "/workspace/m11-proj",
		});
		assert.equal(pricedPromptRes.error, null);
		emitStreamUsage = false;

		await runtime.applyOmpConfig({ sessionMaxCost: 0.05 });
		const blockedRes = await runtime.sendPrompt({
			prompt: "should be blocked by CostGate",
			providerId: "anthropic-main",
			modelId: "claude-sonnet-4-5",
			worktreeRoot: "/workspace/m11-proj",
		});
		assert.ok(
			typeof blockedRes.error === "string" && /cost cap/i.test(blockedRes.error),
			`Expected CostGate refusal when spend exceeds sessionMaxCost=0.05, got ${JSON.stringify(blockedRes)}`,
		);

		// Clearing warnCost/maxCost via null / 0 resets to null (never 0) and unblocks CostGate
		handleHostMessage({
			type: "omp.configSync",
			sessionWarnCost: null,
			sessionMaxCost: null,
		});
		await new Promise(r => setTimeout(r, 20));
		eff = runtime.getEffectiveConfig();
		assert.equal(eff.warnCost, null);
		assert.equal(eff.maxCost, null);
		const unblockedRes = await runtime.sendPrompt({
			prompt: "unblocked after null cap",
			providerId: "anthropic-main",
			modelId: "claude-sonnet-4-5",
			worktreeRoot: "/workspace/m11-proj",
		});
		assert.equal(unblockedRes.error, null, "Clearing sessionMaxCost to null must unblock CostGate");

		// Verify /settings-style .set() writes are NOT masked by runtime overrides and flush to config.yml
		const {
			cfgComposerShape,
			cfgSymbolPreset,
			cfgThemeDark,
		} = await import("@oh-my-pi/pi-coding-agent/modes/settings");
		const {
			cfgHideThinkingBlock,
			cfgSessionMaxCost,
		} = await import("@oh-my-pi/pi-coding-agent/session/settings");
		assert.ok(runtime.settings, "runtime.settings must exist");
		cfgComposerShape.set(runtime.settings!, "rail");
		cfgSymbolPreset.set(runtime.settings!, "unicode");
		cfgThemeDark.set(runtime.settings!, "nord");
		cfgHideThinkingBlock.set(runtime.settings!, true);
		cfgSessionMaxCost.set(runtime.settings!, 42);
		await runtime.settings!.flush();
		await new Promise(r => setTimeout(r, 40));
		eff = runtime.getEffectiveConfig();
		assert.equal(eff.composerShape, "rail");
		assert.equal(eff.symbolPreset, "unicode");
		assert.equal(eff.darkTheme, "nord");
		assert.equal(eff.hideThinkingBlock, true);
		assert.equal(eff.maxCost, 42);
		const flushedConfig = vfsStore.readFileSync("/workspace/.omp/agent/config.yml", "utf8");
		assert.ok(flushedConfig.includes("shape: rail"), `Expected shape: rail in config.yml, got:\n${flushedConfig}`);
		assert.ok(flushedConfig.includes("symbolPreset: unicode"), `Expected symbolPreset: unicode in config.yml, got:\n${flushedConfig}`);
		assert.ok(flushedConfig.includes("dark: nord"), `Expected dark: nord in config.yml, got:\n${flushedConfig}`);
		assert.ok(flushedConfig.includes("hideThinkingBlock: true"), `Expected hideThinkingBlock: true in config.yml, got:\n${flushedConfig}`);
		assert.ok(flushedConfig.includes("maxCost: 42"), `Expected maxCost: 42 in config.yml, got:\n${flushedConfig}`);

		// Trim whitespace in getEffectiveConfig() fallback when settings is absent
		const preInitRuntime = new OmpAgentRuntime({ transport: () => {} });
		await preInitRuntime.applyOmpConfig({ darkTheme: "  custom-dark  ", lightTheme: "  custom-light  " });
		const preInitEff = preInitRuntime.getEffectiveConfig();
		assert.equal(preInitEff.darkTheme, "custom-dark");
		assert.equal(preInitEff.lightTheme, "custom-light");
		assert.equal(preInitEff.approvalMode, "write");
		preInitRuntime.dispose();

		// Cold-start unset config resolves to "write" (not upstream "yolo"), and pre-init setApprovalModeOverride persists across init()
		{
			resetVfsForTest();
			const coldDefaultRuntime = new OmpAgentRuntime({ transport: () => {} });
			setDefaultHostBridge(coldDefaultRuntime.bridge);
			await coldDefaultRuntime.init(wasmBytes);
			assert.equal(coldDefaultRuntime.getEffectiveConfig().approvalMode, "write");
			coldDefaultRuntime.dispose();

			resetVfsForTest();
			const coldOverrideRuntime = new OmpAgentRuntime({ transport: () => {} });
			setDefaultHostBridge(coldOverrideRuntime.bridge);
			coldOverrideRuntime.setApprovalModeOverride("always-ask");
			assert.equal(coldOverrideRuntime.getEffectiveConfig().approvalMode, "always-ask");
			await coldOverrideRuntime.init(wasmBytes);
			assert.equal(coldOverrideRuntime.getEffectiveConfig().approvalMode, "always-ask");
			coldOverrideRuntime.dispose();
		}

		// Approval mode sync & session override on live runtime
		await runtime.applyOmpConfig({ approvalMode: "always-ask" });
		assert.equal(runtime.getEffectiveConfig().approvalMode, "always-ask");
		await runtime.applyOmpConfig({ approvalMode: "yolo" });
		assert.equal(runtime.getEffectiveConfig().approvalMode, "yolo");
		runtime.setApprovalModeOverride("always-ask-cached");
		assert.equal(runtime.getEffectiveConfig().approvalMode, "always-ask-cached");
		runtime.setApprovalModeOverride(null);
		assert.equal(runtime.getEffectiveConfig().approvalMode, "yolo");

		// Hardened tools-desktop-stub approval grants, trailing-slash folder keys, and unshared undefined-session stores
		const toolsStub = await import("./shims/stubs/tools-desktop-stub.ts");
		assert.equal(toolsStub.approvalDirectoryKey("/workspace/src"), "/workspace/src/");
		assert.equal(toolsStub.approvalDirectoryKey("/workspace/src/"), "/workspace/src/");
		const grants = toolsStub.getApprovalGrants("/workspace/.omp/agent", "sess-1");
		grants.record("read\0/workspace/src/a.ts", "read", "session");
		assert.equal(grants.present(["read\0/workspace/src/a.ts", "write\0/workspace/src/a.ts"]).has("read\0/workspace/src/a.ts"), true);
		assert.equal(grants.present(["write\0/workspace/src/a.ts"]).size, 0);
		grants.clear();
		assert.equal(grants.present(["read\0/workspace/src/a.ts"]).size, 0);

		const ephemeralA = toolsStub.getApprovalGrants("/agent", undefined);
		const ephemeralB = toolsStub.getApprovalGrants("/agent", undefined);
		ephemeralA.record("read\0/workspace/x.ts", "read", "session");
		assert.equal(ephemeralA.present(["read\0/workspace/x.ts"]).has("read\0/workspace/x.ts"), true);
		assert.equal(ephemeralB.present(["read\0/workspace/x.ts"]).size, 0);

		await runtime.stopTUI();
		runtime.dispose();
		modelRegistryShim.resetForTest();
	}

	// 6d. /settings fullscreen overlay renders cleanly without unhandled rejections and closes on Escape
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();

		const tuiChunks: string[] = [];
		const unhandled: unknown[] = [];
		const onUnhandled = (err: unknown) => unhandled.push(err);
		process.on("unhandledRejection", onUnhandled);
		try {
			const runtime = new OmpAgentRuntime({
				dark: true,
				columns: 110,
				rows: 32,
				transport: (msg: Record<string, unknown>) => {
					if (msg.type === "tui.output" && typeof msg.data === "string") {
						tuiChunks.push(msg.data);
					}
				},
			});
			setDefaultHostBridge(runtime.bridge);
			await runtime.init(wasmBytes);
			await runtime.startTUI({ columns: 110, rows: 32, dark: true, worktreeRoot: "/workspace/settings-proj" });
			await new Promise(r => setTimeout(r, 40));

			const beforeCount = tuiChunks.length;
			assert.ok(runtime.mode?.composer?.onSubmit, "composer.onSubmit must be initialized");
			await runtime.mode!.composer.onSubmit("/settings");
			await new Promise(r => setTimeout(r, 150));

			const settingsOutput = tuiChunks.slice(beforeCount).join("");
			assert.equal(unhandled.length, 0, `/settings must not trigger unhandled rejections: ${String(unhandled[0])}`);
			assert.ok(
				/Appearance|Composer|Settings/.test(settingsOutput),
				`Expected /settings overlay output to include Appearance/Composer/Settings, got snippet: ${JSON.stringify(settingsOutput.slice(0, 400))}`,
			);

			// Close fullscreen /settings overlay via Escape
			runtime.sendTUIInput("\x1b");
			await new Promise(r => setTimeout(r, 80));
			assert.equal(unhandled.length, 0, `Closing /settings with Escape must not reject: ${String(unhandled[0])}`);

			await runtime.stopTUI();
			runtime.dispose();
			modelRegistryShim.resetForTest();
		} finally {
			process.off("unhandledRejection", onUnhandled);
		}
	}

	// 6e. /stats slash command & stats.launch RPC + invalid port handling + stub delegation
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();

		const statsLaunchCalls: Array<Record<string, unknown>> = [];
		const tuiChunks: string[] = [];
		const runtime = new OmpAgentRuntime({
			dark: true,
			columns: 110,
			rows: 32,
			transport: (msg: Record<string, unknown>) => {
				if (msg.type === "tui.output" && typeof msg.data === "string") {
					tuiChunks.push(msg.data);
				}
				if (msg.type === "stats.launch" && typeof msg.requestId === "string") {
					statsLaunchCalls.push(msg);
					const requestedPort = typeof msg.port === "number" ? msg.port : 3847;
					queueMicrotask(() => {
						runtime.bridge.receive({
							type: "stats.launchResult",
							requestId: msg.requestId,
							ok: true,
							url: `http://127.0.0.1:${requestedPort}/#/overview?range=24h`,
							port: requestedPort,
						});
					});
				}
			},
		});
		setDefaultHostBridge(runtime.bridge);
		await runtime.init(wasmBytes);
		await runtime.startTUI({ columns: 110, rows: 32, dark: true, worktreeRoot: "/workspace/stats-proj" });
		await new Promise(r => setTimeout(r, 40));

		assert.ok(runtime.mode?.composer?.onSubmit, "composer.onSubmit must be initialized");
		const idx0 = tuiChunks.length;
		await runtime.mode!.composer.onSubmit("/stats");
		await new Promise(r => setTimeout(r, 40));
		const out0 = tuiChunks.slice(idx0).join("");
		assert.ok(
			out0.includes("Dashboard available at: http://127.0.0.1:3847/#/overview?range=24h"),
			`Expected /stats status URL in TUI output, got snippet: ${JSON.stringify(out0.slice(0, 400))}`,
		);

		const idx1 = tuiChunks.length;
		await runtime.mode!.composer.onSubmit("/stats --port 4123");
		await new Promise(r => setTimeout(r, 40));
		const out1 = tuiChunks.slice(idx1).join("");
		assert.ok(
			out1.includes("Dashboard available at: http://127.0.0.1:4123/#/overview?range=24h"),
			`Expected /stats --port 4123 status URL in TUI output, got snippet: ${JSON.stringify(out1.slice(0, 400))}`,
		);

		const idx2 = tuiChunks.length;
		await runtime.mode!.composer.onSubmit("/stats --port 99999");
		await new Promise(r => setTimeout(r, 40));
		const out2 = tuiChunks.slice(idx2).join("");
		assert.ok(
			out2.includes("Invalid port 99999"),
			`Expected invalid port error message in TUI output, got snippet: ${JSON.stringify(out2.slice(0, 400))}`,
		);

		assert.equal(statsLaunchCalls.length, 2, "Only valid /stats calls should emit stats.launch RPC");
		assert.equal(statsLaunchCalls[0]?.port, undefined);
		assert.equal(statsLaunchCalls[1]?.port, 4123);

		const ompStatsStub = await import("./shims/stubs/omp-stats-stub.ts");
		const stubHandle = await ompStatsStub.startServer(4011);
		assert.equal(stubHandle.port, 4011);
		assert.equal(statsLaunchCalls.length, 3);

		await runtime.stopTUI();
		runtime.dispose();
		modelRegistryShim.resetForTest();
	}

	// 6f. Cold launch in Light Mode + runtime.setTheme(true/false) updates statusline ANSI palette
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();

		const lightRuntime = new OmpAgentRuntime({
			dark: false,
			columns: 100,
			rows: 30,
			transport: () => {},
		});
		setDefaultHostBridge(lightRuntime.bridge);
		await lightRuntime.init(wasmBytes);
		await lightRuntime.startTUI({ columns: 100, rows: 30, dark: false, worktreeRoot: "/workspace/light-proj" });
		await new Promise(r => setTimeout(r, 40));

		const belowWidgetsColdLight = (lightRuntime.mode?.hud.widgets.below() ?? []).find(
			(w: any) => w.key === "openrouter-statusline",
		);
		const coldLightContent = Array.isArray(belowWidgetsColdLight?.content)
			? belowWidgetsColdLight.content.join("\n")
			: "";
		assert.ok(
			coldLightContent.includes("\x1b[38;5;162m"),
			`Expected light statusline ANSI-256 (162) on cold launch with dark: false, got: ${JSON.stringify(coldLightContent)}`,
		);

		lightRuntime.setTheme(true);
		await new Promise(r => setTimeout(r, 30));
		const belowWidgetsAfterDark = (lightRuntime.mode?.hud.widgets.below() ?? []).find(
			(w: any) => w.key === "openrouter-statusline",
		);
		const afterDarkContent = Array.isArray(belowWidgetsAfterDark?.content)
			? belowWidgetsAfterDark.content.join("\n")
			: "";
		assert.ok(
			afterDarkContent.includes("\x1b[38;5;218m"),
			`Expected dark statusline ANSI-256 (218) after setTheme(true), got: ${JSON.stringify(afterDarkContent)}`,
		);

		await lightRuntime.stopTUI();
		lightRuntime.dispose();
		modelRegistryShim.resetForTest();
	}

	console.log("[6/6] M11 omp.configSync + modelOverrides + PastelStatusline presets + CostGate + getEffectiveConfig + /settings + /stats OK");
}

// 7. Track C: Bun.Glob + VfsFileHandle.readLines() & lazy-load + agentDir/getSessionsDir alignment + full /resume lifecycle.
{
	// 7a. Bun.Glob (VFS-backed) match(), scanSync(), scan(), braces, char classes, dot, absolute, onlyFiles, ENOENT/ENOTDIR, symlink cycle + depth cap, ReDoS safety
	{
		resetVfsForTest();
		setVfsRootAliases({ worktreeRoot: "/workspace/glob-proj", ompConfigRoot: "/workspace/.omp" });
		hydrateVfs({
			dirs: [
				"/workspace/glob-proj",
				"/workspace/glob-proj/sub",
				"/workspace/glob-proj/sub/deep",
				"/workspace/glob-proj/.hidden-dir",
			],
			files: {
				"/workspace/glob-proj/2027-01-01_abc123.jsonl": "{\"type\":\"session\"}\n",
				"/workspace/glob-proj/other.jsonl": "{\"type\":\"session\"}\n",
				"/workspace/glob-proj/notes.bak": "backup\n",
				"/workspace/glob-proj/.hidden.jsonl": "{}\n",
				"/workspace/glob-proj/.hidden-dir/inside.jsonl": "{}\n",
				"/workspace/glob-proj/sub/nested.jsonl": "{}\n",
				"/workspace/glob-proj/sub/deep/leaf.jsonl": "{}\n",
				"/workspace/glob-proj/file+name[1].ts": "export {};\n",
			},
		});

		const gJsonl = new Bun.Glob("*.jsonl");
		assert.equal(gJsonl.match("foo.jsonl"), true);
		assert.equal(gJsonl.match("sub/foo.jsonl"), false);
		assert.deepEqual(
			Array.from(gJsonl.scanSync({ cwd: "/workspace/glob-proj" })),
			["2027-01-01_abc123.jsonl", "other.jsonl"],
		);
		assert.deepEqual(
			await Array.fromAsync(gJsonl.scan({ cwd: "/workspace/glob-proj", absolute: true })),
			["/workspace/glob-proj/2027-01-01_abc123.jsonl", "/workspace/glob-proj/other.jsonl"],
		);

		// *_${id}.jsonl & *.bak
		const gById = new Bun.Glob("*_abc123.jsonl");
		assert.deepEqual(Array.from(gById.scanSync("/workspace/glob-proj")), ["2027-01-01_abc123.jsonl"]);
		assert.deepEqual(Array.from(new Bun.Glob("*.bak").scanSync("/workspace/glob-proj")), ["notes.bak"]);

		// **/*.jsonl and */*.jsonl
		assert.deepEqual(
			Array.from(new Bun.Glob("**/*.jsonl").scanSync({ cwd: "/workspace/glob-proj" })),
			["2027-01-01_abc123.jsonl", "other.jsonl", "sub/deep/leaf.jsonl", "sub/nested.jsonl"],
		);
		assert.deepEqual(
			Array.from(new Bun.Glob("*/*.jsonl").scanSync({ cwd: "/workspace/glob-proj" })),
			["sub/nested.jsonl"],
		);

		// dot option + explicit leading dot pattern
		assert.deepEqual(
			Array.from(new Bun.Glob("*.jsonl").scanSync({ cwd: "/workspace/glob-proj", dot: true })),
			[".hidden.jsonl", "2027-01-01_abc123.jsonl", "other.jsonl"],
		);
		assert.deepEqual(
			Array.from(new Bun.Glob(".*.jsonl").scanSync({ cwd: "/workspace/glob-proj" })),
			[".hidden.jsonl"],
		);

		// {a,b}, [abc], [!abc], ?, regex metachar escaping
		const gBraces = new Bun.Glob("*{.jsonl,.bak}");
		assert.equal(gBraces.match("a.jsonl"), true);
		assert.equal(gBraces.match("a.bak"), true);
		assert.equal(gBraces.match("a.txt"), false);
		const gCharClass = new Bun.Glob("file_[ab][!c].ts");
		assert.equal(gCharClass.match("file_ax.ts"), true);
		assert.equal(gCharClass.match("file_ac.ts"), false);
		assert.equal(gCharClass.match("file_cx.ts"), false);
		assert.equal(new Bun.Glob("file+name[1].ts").match("file+name[1].ts"), false);
		assert.equal(new Bun.Glob("file+name\\[1\\].ts").match("file+name[1].ts"), true);

		// onlyFiles: false yields directories too
		const allTop = Array.from(new Bun.Glob("*").scanSync({ cwd: "/workspace/glob-proj", onlyFiles: false }));
		assert.ok(allTop.includes("sub") && allTop.includes("other.jsonl"));
		const filesOnlyTop = Array.from(new Bun.Glob("*").scanSync({ cwd: "/workspace/glob-proj" }));
		assert.equal(filesOnlyTop.includes("sub"), false);

		// Non-existent cwd & file-as-cwd yield nothing gracefully (ENOENT / ENOTDIR)
		assert.deepEqual(Array.from(gJsonl.scanSync({ cwd: "/workspace/does-not-exist" })), []);
		assert.deepEqual(Array.from(gJsonl.scanSync({ cwd: "/workspace/glob-proj/other.jsonl" })), []);
		assert.deepEqual(await Array.fromAsync(gJsonl.scan({ cwd: "/workspace/does-not-exist" })), []);

		// Default cwd "." resolves via vfsStore
		assert.deepEqual(
			Array.from(new Bun.Glob("*.bak").scanSync()),
			["notes.bak"],
		);

		// Symlink cycle guard & 32-level depth cap
		applyExternalChange("/workspace/glob-proj/sub/loop", { kind: "symlink", target: "/workspace/glob-proj" });
		const cycleRes = Array.from(
			new Bun.Glob("**/*.jsonl").scanSync({ cwd: "/workspace/glob-proj", followSymlinks: true }),
		);
		assert.deepEqual(
			cycleRes,
			["2027-01-01_abc123.jsonl", "other.jsonl", "sub/deep/leaf.jsonl", "sub/nested.jsonl"],
			"followSymlinks must guard visited directories and avoid infinite symlink loops",
		);

		let deepPath = "/workspace/glob-proj/depth";
		for (let i = 1; i <= 36; i++) deepPath += `/d${i}`;
		vfsStore.mkdirSync(deepPath, { recursive: true });
		vfsStore.writeFileSync(`${deepPath}/too-deep.jsonl`, "{}\n");
		const depthBounded = Array.from(new Bun.Glob("**/*.jsonl").scanSync({ cwd: "/workspace/glob-proj" }));
		assert.equal(
			depthBounded.some(p => p.endsWith("too-deep.jsonl")),
			false,
			"scanSync must cap recursion depth at 32",
		);

		// ReDoS safety: multi-star mismatch must complete near-instantly (< 50ms)
		const t0 = performance.now();
		assert.equal(new Bun.Glob("*a*a*a*a*a*a*a*a*a*a*b").match("a".repeat(80)), false);
		assert.ok(performance.now() - t0 < 50, "Glob.match must not exhibit catastrophic backtracking");

		// Leading "./" normalization in Glob constructor & scanSync, plus reversed char-class [z-a] safety
		assert.equal(new Bun.Glob("./*.jsonl").match("a.jsonl"), true);
		assert.equal(new Bun.Glob("./*.jsonl").match("./a.jsonl"), true);
		assert.deepEqual(
			Array.from(new Bun.Glob("./*.jsonl").scanSync({ cwd: "/workspace/glob-proj" })),
			["2027-01-01_abc123.jsonl", "other.jsonl"],
		);
		assert.equal(new Bun.Glob("./.hidden.jsonl").match(".hidden.jsonl"), true);
		assert.equal(new Bun.Glob("[z-a]").match("[z-a]"), true);
		assert.equal(new Bun.Glob("[z-a]").match("a"), false);
		assert.equal(new Bun.Glob("[z-a]*.txt").match("[z-a]ok.txt"), true);
	}

	// 7b. VfsFileHandle.readLines() + lazy-load (sync fallback & asyncOp > 1 MiB)
	{
		resetVfsForTest();
		hydrateVfs({
			dirs: ["/workspace/lines"],
			files: {
				"/workspace/lines/lf.txt": "alpha\nbeta\ngamma\n",
				"/workspace/lines/crlf.txt": "one\r\ntwo\r\nthree\r\n",
				"/workspace/lines/no-eol.txt": "first\nsecond",
				"/workspace/lines/blank-mid.txt": "a\n\nb\n",
				"/workspace/lines/empty.txt": "",
			},
		});

		const readAllLines = async (p: string): Promise<string[]> => {
			const h = await vfsFsPromises.open(p, "r");
			try {
				const out: string[] = [];
				for await (const line of h.readLines()) out.push(line);
				return out;
			} finally {
				await h.close();
			}
		};

		assert.deepEqual(await readAllLines("/workspace/lines/lf.txt"), ["alpha", "beta", "gamma"]);
		assert.deepEqual(await readAllLines("/workspace/lines/crlf.txt"), ["one", "two", "three"]);
		assert.deepEqual(await readAllLines("/workspace/lines/no-eol.txt"), ["first", "second"]);
		assert.deepEqual(await readAllLines("/workspace/lines/blank-mid.txt"), ["a", "", "b"]);
		assert.deepEqual(await readAllLines("/workspace/lines/empty.txt"), []);

		// Metadata-only hydrated file loaded lazily via sync fallback (openSync + readSync + VfsFileHandle)
		const metaContent = "line-1\nline-2\nline-3\n";
		hydrateVfs({
			entries: [
				{
					path: "/workspace/lines/meta-sync.txt",
					isDirectory: false,
					size: metaContent.length,
					mtimeMs: 1234,
				},
			],
		});
		setVfsSyncFallback((op, normPath) => {
			if (normPath === "/workspace/lines/meta-sync.txt") {
				if (op === "stat") return { found: true, kind: "file", size: metaContent.length, mtimeMs: 1234 };
				if (op === "read") return { found: true, kind: "file", content: metaContent, size: metaContent.length, mtimeMs: 1234 };
			}
			return null;
		});
		const syncFd = vfsNodeFs.openSync("/workspace/lines/meta-sync.txt", "r");
		const syncBuf = new Uint8Array(64);
		const syncBytesRead = vfsNodeFs.readSync(syncFd, syncBuf, 0, syncBuf.byteLength, 0);
		vfsNodeFs.closeSync(syncFd);
		assert.equal(new TextDecoder().decode(syncBuf.subarray(0, syncBytesRead)), metaContent);
		assert.deepEqual(await readAllLines("/workspace/lines/meta-sync.txt"), ["line-1", "line-2", "line-3"]);
		setVfsSyncFallback(null);

		// Metadata-only > 1 MiB file loaded via asyncOp({ op: "read" })
		const bigPayload = `${"X".repeat(300_000)}\nsecond-big-line\n`;
		hydrateVfs({
			entries: [
				{
					path: "/workspace/lines/meta-async.txt",
					isDirectory: false,
					size: bigPayload.length,
					mtimeMs: 5678,
				},
			],
		});
		const asyncReadOps: string[] = [];
		setVfsTransport(msg => {
			if (msg.type === "vfs.asyncOp" && msg.op === "read" && typeof msg.requestId === "string") {
				asyncReadOps.push(String(msg.path));
				queueMicrotask(() => {
					handleHostMessage({
						type: "vfs.result",
						requestId: msg.requestId,
						ok: true,
						contentBase64: Buffer.from(bigPayload, "utf8").toString("base64"),
						size: bigPayload.length,
					});
				});
			}
		});
		assert.equal(await vfsFsPromises.readFile("/workspace/lines/meta-async.txt", "utf8"), bigPayload);
		assert.deepEqual(asyncReadOps, ["/workspace/lines/meta-async.txt"]);
		// Also verify VfsFileHandle.read + readLines on a fresh metadata-only file via asyncOp,
		// ensuring fs.promises.open(p, "r") does NOT trigger an eager sync fallback read.
		let syncReadDuringOpen = 0;
		setVfsSyncFallback(op => {
			if (op === "read") syncReadDuringOpen++;
			return null;
		});
		hydrateVfs({
			entries: [
				{
					path: "/workspace/lines/meta-handle.txt",
					isDirectory: false,
					size: bigPayload.length,
					mtimeMs: 5679,
				},
			],
		});
		const hAsync = await vfsFsPromises.open("/workspace/lines/meta-handle.txt", "r");
		assert.equal(syncReadDuringOpen, 0, "fs.promises.open(p, 'r') must not trigger eager Layer 2 sync read");
		const headBuf = new Uint8Array(10);
		const readRes = await hAsync.read(headBuf, 0, 10, 0);
		assert.equal(readRes.bytesRead, 10);
		assert.equal(new TextDecoder().decode(headBuf), "XXXXXXXXXX");
		const asyncLines: string[] = [];
		for await (const l of hAsync.readLines()) asyncLines.push(l);
		await hAsync.close();
		assert.equal(asyncLines.length, 2);
		assert.equal(asyncLines[1], "second-big-line");

		// Bun.file().text() / .json() / .bytes() / .arrayBuffer() must lazy-load metadata-only files via asyncOp
		const jsonObj = { track: "c", ok: true };
		const jsonStr = JSON.stringify(jsonObj);
		hydrateVfs({
			entries: [
				{ path: "/workspace/lines/meta-bun.json", isDirectory: false, size: jsonStr.length, mtimeMs: 6000 },
				{ path: "/workspace/lines/meta-bun-bytes.json", isDirectory: false, size: jsonStr.length, mtimeMs: 6001 },
				{ path: "/workspace/lines/meta-bun-ab.json", isDirectory: false, size: jsonStr.length, mtimeMs: 6002 },
			],
		});
		setVfsTransport(msg => {
			if (msg.type === "vfs.asyncOp" && msg.op === "read" && typeof msg.requestId === "string") {
				queueMicrotask(() => {
					handleHostMessage({
						type: "vfs.result",
						requestId: msg.requestId,
						ok: true,
						contentBase64: Buffer.from(jsonStr, "utf8").toString("base64"),
						size: jsonStr.length,
					});
				});
			}
		});
		assert.equal(await Bun.file("/workspace/lines/meta-bun.json").text(), jsonStr);
		assert.deepEqual(await Bun.file("/workspace/lines/meta-bun.json").json(), jsonObj);
		assert.equal(new TextDecoder().decode(await Bun.file("/workspace/lines/meta-bun-bytes.json").bytes()), jsonStr);
		assert.equal(new TextDecoder().decode(new Uint8Array(await Bun.file("/workspace/lines/meta-bun-ab.json").arrayBuffer())), jsonStr);

		// Sync readFileSync / readSync on unloaded >0 byte file when Layer 2 sync fails must throw EIO / EFBIG (never 0 bytes)
		hydrateVfs({
			entries: [
				{ path: "/workspace/lines/unloaded-small.txt", isDirectory: false, size: 128, mtimeMs: 6003 },
				{ path: "/workspace/lines/unloaded-big.txt", isDirectory: false, size: 1_200_000, mtimeMs: 6004 },
			],
		});
		assert.throws(() => vfsNodeFs.readFileSync("/workspace/lines/unloaded-small.txt", "utf8"), (err: any) => err?.code === "EIO");
		assert.throws(() => vfsNodeFs.readFileSync("/workspace/lines/unloaded-big.txt", "utf8"), (err: any) => err?.code === "EFBIG");
		const unloadedFd = vfsNodeFs.openSync("/workspace/lines/unloaded-big.txt", "r");
		assert.throws(
			() => vfsNodeFs.readSync(unloadedFd, new Uint8Array(16), 0, 16, 0),
			(err: any) => err?.code === "EFBIG",
		);
		vfsNodeFs.closeSync(unloadedFd);
		setVfsSyncFallback(null);

		// ensureFileLoadedAsync: in-flight read deduplication + concurrent write/delete non-clobbering
		hydrateVfs({
			entries: [
				{ path: "/workspace/lines/dedup.txt", isDirectory: false, size: 10, mtimeMs: 7000 },
				{ path: "/workspace/lines/race-write.txt", isDirectory: false, size: 16, mtimeMs: 7001 },
				{ path: "/workspace/lines/race-delete.txt", isDirectory: false, size: 16, mtimeMs: 7002 },
			],
		});
		const deferredReads = new Map<string, string>();
		let dedupReadCount = 0;
		setVfsTransport(msg => {
			if (msg.type === "vfs.asyncOp" && msg.op === "read" && typeof msg.requestId === "string") {
				if (msg.path === "/workspace/lines/dedup.txt") dedupReadCount++;
				deferredReads.set(String(msg.path), msg.requestId);
			}
		});
		const pDedup1 = vfsStore.ensureFileLoadedAsync("/workspace/lines/dedup.txt");
		const pDedup2 = vfsStore.ensureFileLoadedAsync("/workspace/lines/dedup.txt");
		assert.equal(dedupReadCount, 1, "Concurrent ensureFileLoadedAsync calls must coalesce into a single asyncOp('read')");
		handleHostMessage({
			type: "vfs.result",
			requestId: deferredReads.get("/workspace/lines/dedup.txt"),
			ok: true,
			contentBase64: Buffer.from("dedup-data", "utf8").toString("base64"),
		});
		const [rDedup1, rDedup2] = await Promise.all([pDedup1, pDedup2]);
		assert.equal(new TextDecoder().decode(rDedup1), "dedup-data");
		assert.equal(new TextDecoder().decode(rDedup2), "dedup-data");

		const pRaceWrite = vfsStore.ensureFileLoadedAsync("/workspace/lines/race-write.txt");
		vfsStore.writeFileSync("/workspace/lines/race-write.txt", "fresh-concurrent-write");
		handleHostMessage({
			type: "vfs.result",
			requestId: deferredReads.get("/workspace/lines/race-write.txt"),
			ok: true,
			contentBase64: Buffer.from("stale-disk-bytes", "utf8").toString("base64"),
		});
		const raceWriteRes = await pRaceWrite;
		assert.equal(new TextDecoder().decode(raceWriteRes), "fresh-concurrent-write");
		assert.equal(vfsStore.readFileSync("/workspace/lines/race-write.txt", "utf8"), "fresh-concurrent-write");

		const pRaceDelete = vfsStore.ensureFileLoadedAsync("/workspace/lines/race-delete.txt");
		vfsStore.unlinkSync("/workspace/lines/race-delete.txt");
		handleHostMessage({
			type: "vfs.result",
			requestId: deferredReads.get("/workspace/lines/race-delete.txt"),
			ok: true,
			contentBase64: Buffer.from("ghost-content", "utf8").toString("base64"),
		});
		await assert.rejects(() => pRaceDelete, (err: any) => err?.code === "ENOENT");
		assert.equal(vfsStore.existsSync("/workspace/lines/race-delete.txt"), false);

		setVfsTransport(null);
	}

	// 7c. Full /resume lifecycle: agentDir/getSessionsDir alignment, flush on stopTUI, reload & reopen (including >256 KiB metadata-only session)
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();

		const realOmpRoot = "/var/mobile/Containers/Shared/AppGroup/track-c/omp";
		const realWorktreeA = "/var/mobile/Containers/Shared/AppGroup/track-c/worktrees/proj-a";
		const realWorktreeB = "/var/mobile/Containers/Shared/AppGroup/track-c/worktrees/proj-b";
		const realAgentDir = `${realOmpRoot}/agent`;
		const realSessionsRoot = `${realAgentDir}/sessions`;

		// Part 1: Verify OmpAgentRuntime startup order (init() BEFORE runtime.hydrate, then startTUI + stopTUI flushes SessionManager before VFS writes)
		const vfsWrites: Array<Record<string, unknown>> = [];
		setVfsTransport(msg => {
			if (msg.type === "vfs.write" || msg.type === "vfs.append" || msg.type === "vfs.mkdir") {
				vfsWrites.push(msg);
			}
		});

		const runtime = new OmpAgentRuntime({
			dark: true,
			columns: 90,
			rows: 26,
			transport: () => {},
		});
		setDefaultHostBridge(runtime.bridge);
		await runtime.init(wasmBytes);

		// Now push runtime.hydrate with custom ompConfigRoot & worktreeRoot (matching WKWebView sequence)
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: realOmpRoot,
				worktreeRoot: realWorktreeA,
				entries: [
					{ path: realOmpRoot, isDirectory: true, size: 0, mtimeMs: 1000 },
					{ path: realAgentDir, isDirectory: true, size: 0, mtimeMs: 1000 },
					{ path: realWorktreeA, isDirectory: true, size: 0, mtimeMs: 1000 },
				],
			},
		});
		await runtime.startTUI({ worktreeRoot: realWorktreeA });

		assert.equal(getAgentDir(), realAgentDir, "getAgentDir() must resolve inside <ompConfigRoot>/agent");
		assert.equal(getSessionsDir(), realSessionsRoot, "getSessionsDir() must resolve inside <ompConfigRoot>/agent/sessions");
		assert.ok(
			runtime.sessionManager?.getSessionDir().startsWith(realSessionsRoot),
			`SessionManager sessionDir (${runtime.sessionManager?.getSessionDir()}) must live under ${realSessionsRoot}`,
		);

		runtime.sessionManager!.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Persist me before stopTUI" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Persisted across reload!" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 10, output: 12, cacheRead: 0, cacheWrite: 0, totalTokens: 22, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		await runtime.sessionManager!.setSessionName("Track C Runtime Session");
		await runtime.sessionManager!.flush();
		await flushVfsWrites();
		const runtimeSessionPath = runtime.sessionManager!.getSessionFile()!;
		const runtimeSessionId = runtime.sessionManager!.getSessionId();
		const runtimeSessionDir = runtime.sessionManager!.getSessionDir();
		const runtimeLaunchDir = runtime.sessionManager!.getLaunchSessionDir();

		vfsWrites.length = 0;
		runtime.sessionManager!.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Unflushed before stopTUI" }],
			timestamp: Date.now(),
		});
		await runtime.stopTUI(true);
		await runtime.dispose();

		const flushedContent = vfsStore.readFileSync(runtimeSessionPath, "utf8") as string;
		assert.ok(flushedContent.includes("Persist me before stopTUI"));
		assert.ok(flushedContent.includes("Persisted across reload!"));
		assert.ok(flushedContent.includes("Unflushed before stopTUI"), "stopTUI must flush SessionManager before VFS flush");
		assert.ok(
			vfsWrites.some(w => typeof w.path === "string" && w.path === runtimeSessionPath),
			"stopTUI must flush session file writes to VFS transport",
		);

		// Part 2: Create a second (>256 KiB) session in project B so we also test metadata-only hydration + All projects listing
		const smB = SessionManager.create(realWorktreeB);
		const largeBody = `Large context: ${"Z".repeat(280_000)}`;
		smB.appendMessage({
			role: "user",
			content: [{ type: "text", text: largeBody }],
			timestamp: Date.now(),
		});
		smB.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Large session answer" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 10, output: 10, cacheRead: 0, cacheWrite: 0, totalTokens: 20, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		await smB.setSessionName("Large Project B Session");
		await smB.flush();
		await flushVfsWrites();
		const sessionBPath = smB.getSessionFile()!;
		const sessionBId = smB.getSessionId();
		const sessionBDir = smB.getSessionDir();
		const sessionBContent = vfsStore.readFileSync(sessionBPath, "utf8") as string;
		assert.ok(sessionBContent.length > 262_144, "Project B session must exceed 256 KiB");

		// Part 3: Simulate full app reload (resetVfsForTest + hydrateVfs: session A inline, session B metadata-only loaded via asyncOp)
		resetVfsForTest();
		setVfsTransport(msg => {
			if (msg.type === "vfs.asyncOp" && msg.op === "read" && msg.path === sessionBPath && typeof msg.requestId === "string") {
				queueMicrotask(() => {
					handleHostMessage({
						type: "vfs.result",
						requestId: msg.requestId,
						ok: true,
						contentBase64: Buffer.from(sessionBContent, "utf8").toString("base64"),
						size: sessionBContent.length,
					});
				});
			}
		});

		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: realOmpRoot,
				worktreeRoot: realWorktreeA,
				entries: [
					{ path: realOmpRoot, isDirectory: true, size: 0, mtimeMs: 2000 },
					{ path: realAgentDir, isDirectory: true, size: 0, mtimeMs: 2000 },
					{ path: realSessionsRoot, isDirectory: true, size: 0, mtimeMs: 2000 },
					{ path: runtimeSessionDir, isDirectory: true, size: 0, mtimeMs: 2000 },
					{
						path: runtimeSessionPath,
						isDirectory: false,
						size: flushedContent.length,
						mtimeMs: 2000,
						contentBase64: Buffer.from(flushedContent, "utf8").toString("base64"),
					},
					{ path: sessionBDir, isDirectory: true, size: 0, mtimeMs: 2001 },
					// >256 KiB metadata-only hydrated file (no contentBase64)
					{
						path: sessionBPath,
						isDirectory: false,
						size: sessionBContent.length,
						mtimeMs: 2001,
					},
					{ path: realWorktreeA, isDirectory: true, size: 0, mtimeMs: 2000 },
					{ path: realWorktreeB, isDirectory: true, size: 0, mtimeMs: 2000 },
				],
			},
		});

		assert.equal(getAgentDir(), realAgentDir);
		assert.equal(getSessionsDir(), realSessionsRoot);

		// Verify /resume current-project picker lists Session A
		const pickerListing = await SessionManager.listForPicker(realWorktreeA, runtimeSessionDir);
		const listedA = await pickerListing.complete;
		assert.ok(
			listedA.some((s: any) => s.id === runtimeSessionId && s.path === runtimeSessionPath),
			`Expected Session A (${runtimeSessionId}) in listForPicker, got ${JSON.stringify(listedA)}`,
		);

		// Verify /resume Tab ("All projects") lists BOTH Session A and metadata-only >256 KiB Session B!
		const allListing = await SessionManager.listAllForPicker(undefined, runtimeLaunchDir);
		const listedAll = await allListing.complete;
		assert.ok(
			listedAll.some((s: any) => s.id === runtimeSessionId),
			`Expected Session A in listAllForPicker, got ${JSON.stringify(listedAll.map((s: any) => s.id))}`,
		);
		assert.ok(
			listedAll.some((s: any) => s.id === sessionBId),
			`Expected >256 KiB metadata-only Session B in listAllForPicker, got ${JSON.stringify(listedAll.map((s: any) => s.id))}`,
		);

		// Reopen both sessions and verify messages are intact
		const reopenedA = await SessionManager.open(runtimeSessionPath, runtimeSessionDir);
		assert.equal(reopenedA.getSessionId(), runtimeSessionId);
		assert.equal(reopenedA.getSessionName(), "Track C Runtime Session");
		const msgsA = reopenedA.getEntries().filter((e: any) => e.type === "message");
		assert.equal(msgsA.length, 3);
		assert.equal(msgsA[0].message.content[0].text, "Persist me before stopTUI");
		assert.equal(msgsA[1].message.content[0].text, "Persisted across reload!");
		assert.equal(msgsA[2].message.content[0].text, "Unflushed before stopTUI");

		const reopenedB = await SessionManager.open(sessionBPath, sessionBDir);
		assert.equal(reopenedB.getSessionId(), sessionBId);
		assert.equal(reopenedB.getSessionName(), "Large Project B Session");
		const msgsB = reopenedB.getEntries().filter((e: any) => e.type === "message");
		assert.equal(msgsB.length, 2);
		assert.equal(msgsB[0].message.content[0].text, largeBody);
		assert.equal(msgsB[1].message.content[0].text, "Large session answer");

		setVfsTransport(null);
	}

	// 7d. >1 MiB metadata-only SessionManager.open() direct (with sync read returning null / 413 EFBIG) + negative re-anchor guard + stopTUI flush resilience
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();

		const bigOmpRoot = "/var/mobile/Containers/Shared/AppGroup/track-c-big/omp";
		const bigAgentDir = `${bigOmpRoot}/agent`;
		const bigWorktree = "/var/mobile/Containers/Shared/AppGroup/track-c-big/worktrees/big-proj";
		setVfsRootAliases({ ompConfigRoot: bigOmpRoot, worktreeRoot: bigWorktree });
		setAgentDir(bigAgentDir);
		vfsStore.mkdirSync(bigWorktree, { recursive: true });
		vfsStore.mkdirSync(`${bigAgentDir}/sessions`, { recursive: true });

		const smOver1M = SessionManager.create(bigWorktree);
		const bigChunk1 = `Over-1MiB-Part1: ${"M".repeat(450_000)}`;
		const bigChunk2 = `Over-1MiB-Part2: ${"N".repeat(450_000)}`;
		const bigChunk3 = `Over-1MiB-Part3: ${"P".repeat(450_000)}`;
		for (const chunk of [bigChunk1, bigChunk2, bigChunk3]) {
			smOver1M.appendMessage({
				role: "user",
				content: [{ type: "text", text: chunk }],
				timestamp: Date.now(),
			});
		}
		smOver1M.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Over 1 MiB reply" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 10, output: 10, cacheRead: 0, cacheWrite: 0, totalTokens: 20, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		await smOver1M.setSessionName("Over 1 MiB Session");
		await smOver1M.flush();
		await flushVfsWrites();

		const bigSessionPath = smOver1M.getSessionFile()!;
		const bigSessionId = smOver1M.getSessionId();
		const bigSessionDir = smOver1M.getSessionDir();
		const bigSessionContent = vfsStore.readFileSync(bigSessionPath, "utf8") as string;
		assert.ok(bigSessionContent.length > 1_200_000, `Expected > 1.2 MiB session, got ${bigSessionContent.length}`);

		// Fresh reload: metadata-only >1 MiB entry, sync fallback returns null on read (simulating 413 EFBIG), asyncOp("read") returns full bytes
		resetVfsForTest();
		setVfsSyncFallback((op, normPath) => {
			if (op === "read" && normPath === bigSessionPath) return null;
			return null;
		});
		const bigAsyncReads: string[] = [];
		setVfsTransport(msg => {
			if (msg.type === "vfs.asyncOp" && msg.op === "read" && msg.path === bigSessionPath && typeof msg.requestId === "string") {
				bigAsyncReads.push(String(msg.path));
				queueMicrotask(() => {
					handleHostMessage({
						type: "vfs.result",
						requestId: msg.requestId,
						ok: true,
						contentBase64: Buffer.from(bigSessionContent, "utf8").toString("base64"),
						size: bigSessionContent.length,
					});
				});
			}
		});
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: bigOmpRoot,
				worktreeRoot: bigWorktree,
				entries: [
					{ path: bigOmpRoot, isDirectory: true, size: 0, mtimeMs: 3000 },
					{ path: bigAgentDir, isDirectory: true, size: 0, mtimeMs: 3000 },
					{ path: `${bigAgentDir}/sessions`, isDirectory: true, size: 0, mtimeMs: 3000 },
					{ path: bigSessionDir, isDirectory: true, size: 0, mtimeMs: 3000 },
					{ path: bigSessionPath, isDirectory: false, size: bigSessionContent.length, mtimeMs: 3000 },
					{ path: bigWorktree, isDirectory: true, size: 0, mtimeMs: 3000 },
				],
			},
		});

		assert.throws(
			() => vfsNodeFs.readFileSync(bigSessionPath, "utf8"),
			(err: any) => err?.code === "EFBIG",
			"Sync read of >1 MiB unloaded session when Layer 2 sync fails must throw EFBIG",
		);
		// Open DIRECTLY without calling listAllForPicker() first
		const reopenedBig = await SessionManager.open(bigSessionPath, bigSessionDir);
		assert.deepEqual(bigAsyncReads, [bigSessionPath]);
		assert.equal(reopenedBig.getSessionId(), bigSessionId);
		assert.equal(reopenedBig.getSessionName(), "Over 1 MiB Session");
		const msgsBig = reopenedBig.getEntries().filter((e: any) => e.type === "message");
		assert.equal(msgsBig.length, 4);
		assert.equal(msgsBig[0].message.content[0].text, bigChunk1);
		assert.equal(msgsBig[1].message.content[0].text, bigChunk2);
		assert.equal(msgsBig[2].message.content[0].text, bigChunk3);
		assert.equal(msgsBig[3].message.content[0].text, "Over 1 MiB reply");

		setVfsSyncFallback(null);
		setVfsTransport(null);

		// Negative re-anchor guard + /workspace alias reset + stopTUI flush resilience
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();
		const bridgeOut: Array<Record<string, unknown>> = [];
		const guardRuntime = new OmpAgentRuntime({
			dark: true,
			columns: 80,
			rows: 24,
			transport: msg => bridgeOut.push(msg),
		});
		setDefaultHostBridge(guardRuntime.bridge);
		await guardRuntime.init(wasmBytes);

		// Idle hydrate to custom root, then back to "/workspace" verifies worktreeRoot reset without skipping "/workspace"
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: { ompConfigRoot: "/var/mobile/tmp-omp", worktreeRoot: "/var/mobile/tmp-wt", entries: [] },
		});
		await new Promise(r => setTimeout(r, 30));
		assert.equal(guardRuntime.status().worktreeRoot, "/var/mobile/tmp-wt");

		handleHostMessage({
			type: "runtime.hydrate",
			vfs: { ompConfigRoot: "/workspace/.omp", worktreeRoot: "/workspace", entries: [] },
		});
		await new Promise(r => setTimeout(r, 30));
		assert.equal(guardRuntime.status().worktreeRoot, "/workspace");

		// Idle non-TUI session with messages: runtime.hydrate to a different worktree must flush & replace session so Worktree A never leaks into Worktree B
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: { ompConfigRoot: "/var/mobile/idle-switch/omp", worktreeRoot: "/var/mobile/idle-switch/wt-a", entries: [] },
		});
		await new Promise(r => setTimeout(r, 30));
		const sessionBeforeHydrate = guardRuntime.session!;
		const sessionFileBeforeHydrate = guardRuntime.sessionManager!.getSessionFile()!;
		guardRuntime.sessionManager!.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Flush before idle worktree switch" }],
			timestamp: Date.now(),
		});
		guardRuntime.sessionManager!.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Assistant reply before switch" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 5, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 10, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		sessionBeforeHydrate.agent.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Flush before idle worktree switch" }],
			timestamp: Date.now(),
		});
		assert.equal(sessionBeforeHydrate.messages.length, 1);

		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: "/var/mobile/idle-switch/omp",
				worktreeRoot: "/var/mobile/idle-switch/wt-b",
				entries: [],
			},
		});
		await new Promise(r => setTimeout(r, 40));
		assert.notEqual(guardRuntime.session, sessionBeforeHydrate, "runtime.hydrate must replace idle non-TUI session on worktree switch");
		assert.equal(sessionBeforeHydrate.isDisposed, true);
		assert.equal(guardRuntime.session!.messages.length, 0);
		assert.equal(guardRuntime.status().worktreeRoot, "/var/mobile/idle-switch/wt-b");
		const flushedIdleContent = vfsStore.readFileSync(sessionFileBeforeHydrate, "utf8") as string;
		assert.ok(flushedIdleContent.includes("Flush before idle worktree switch"));

		// Active TUI session: runtime.hydrate must NOT wipe an active running TUI session mid-flight
		await guardRuntime.startTUI({ worktreeRoot: "/var/mobile/idle-switch/wt-b" });
		const activeTuiSession = guardRuntime.session!;
		activeTuiSession.agent.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Preserve active TUI message" }],
			timestamp: Date.now(),
		});
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: "/var/mobile/idle-switch/omp",
				worktreeRoot: "/var/mobile/other-wt",
				entries: [],
			},
		});
		await new Promise(r => setTimeout(r, 30));
		assert.equal(guardRuntime.session, activeTuiSession, "runtime.hydrate must not replace active TUI session mid-flight");
		assert.equal(guardRuntime.session!.isDisposed, false);
		assert.equal(guardRuntime.session!.messages.length, 1);

		// Also verify stopTUI completes teardown & emits tui.exit even if flushVfsWrites rejects
		const origFlushVfs = guardRuntime.flushVfsWrites.bind(guardRuntime);
		guardRuntime.flushVfsWrites = async () => {
			throw new Error("Simulated VFS flush failure");
		};
		await guardRuntime.stopTUI(true);
		assert.equal(guardRuntime.mode, null);
		assert.equal(guardRuntime.driver, null);
		assert.equal(guardRuntime.session, null, "stopTUI must tear down session to prevent auto-resume");
		assert.ok(bridgeOut.some(m => m.type === "tui.exit"), "stopTUI(true) must emit tui.exit even if flushVfsWrites fails");
		guardRuntime.flushVfsWrites = origFlushVfs;

		await guardRuntime.dispose();
		modelRegistryShim.resetForTest();
	}

	// 7e. Per-worktree session isolation, no auto-resume across pane reopen & worktree switch, and /resume directory vs View-all scoping
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();
		setVfsTransport(null);

		const isoOmpRoot = "/var/mobile/Containers/Shared/AppGroup/iso-test/omp";
		const isoAgentDir = `${isoOmpRoot}/agent`;
		const isoSessionsDir = `${isoAgentDir}/sessions`;
		// Sibling worktrees under the same repo path prefix to verify directory scoping excludes sibling worktrees by default
		const worktreeA = "/var/mobile/Containers/Shared/AppGroup/iso-test/repo/wt-a";
		const worktreeB = "/var/mobile/Containers/Shared/AppGroup/iso-test/repo/wt-b";

		const runtime = new OmpAgentRuntime({
			dark: true,
			columns: 90,
			rows: 26,
			transport: () => {},
		});
		setDefaultHostBridge(runtime.bridge);
		await runtime.init(wasmBytes);

		// 1. Hydrate Worktree A & start TUI
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: isoOmpRoot,
				worktreeRoot: worktreeA,
				entries: [
					{ path: isoOmpRoot, isDirectory: true, size: 0, mtimeMs: 1000 },
					{ path: isoAgentDir, isDirectory: true, size: 0, mtimeMs: 1000 },
					{ path: worktreeA, isDirectory: true, size: 0, mtimeMs: 1000 },
					{ path: worktreeB, isDirectory: true, size: 0, mtimeMs: 1000 },
				],
			},
		});
		await runtime.startTUI({ worktreeRoot: worktreeA });
		assert.equal(runtime.session!.messages.length, 0);
		assert.equal(cfgSessionWorktreeScope.get(runtime.settings!), "directory");
		assert.ok(runtime.sessionManager!.getLaunchSessionDir().startsWith(`${isoSessionsDir}/`));

		runtime.session!.agent.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Message in Worktree A" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Message in Worktree A" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Reply in Worktree A" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 5, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 10, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		await runtime.sessionManager!.setSessionName("Worktree A Session");
		const sessionAId = runtime.sessionManager!.getSessionId();
		const sessionAPath = runtime.sessionManager!.getSessionFile()!;
		const sessionADir = runtime.sessionManager!.getSessionDir();
		assert.ok(sessionADir.includes("wt-a"), `Expected Worktree A sessionDir (${sessionADir}) to be scoped to wt-a`);

		// Stop TUI -> persists Worktree A .jsonl & disposes in-memory session
		await runtime.stopTUI(true);
		assert.equal(runtime.session, null);
		assert.equal(runtime.sessionManager, null);
		const persistedA = vfsStore.readFileSync(sessionAPath, "utf8") as string;
		assert.ok(persistedA.includes("Message in Worktree A"));

		// 2. Switch to Worktree B -> must start fresh with 0 messages & sessionDir anchored to Worktree B
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: isoOmpRoot,
				worktreeRoot: worktreeB,
				entries: [],
			},
		});
		await runtime.startTUI({ worktreeRoot: worktreeB });
		assert.equal(runtime.session!.messages.length, 0, "Worktree B must start with 0 messages (no auto-resume / no leak)");
		assert.equal(runtime.status().worktreeRoot, worktreeB);
		assert.notEqual(runtime.sessionManager!.getSessionDir(), sessionADir);
		assert.ok(runtime.sessionManager!.getSessionDir().includes("wt-b"));
		assert.ok(runtime.sessionManager!.getLaunchSessionDir().startsWith(`${isoSessionsDir}/`));
		assert.equal(cfgSessionWorktreeScope.get(runtime.settings!), "directory");

		runtime.session!.agent.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Message in Worktree B" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Message in Worktree B" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Reply in Worktree B" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 5, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 10, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		await runtime.sessionManager!.setSessionName("Worktree B Session");
		const sessionBId = runtime.sessionManager!.getSessionId();
		const sessionBPath = runtime.sessionManager!.getSessionFile()!;

		// Stop TUI in Worktree B, then switch back & reopen in Worktree A -> still 0 messages (no auto-resume)
		await runtime.stopTUI(true);
		assert.ok((vfsStore.readFileSync(sessionBPath, "utf8") as string).includes("Message in Worktree B"));

		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: isoOmpRoot,
				worktreeRoot: worktreeA,
				entries: [],
			},
		});
		await runtime.startTUI({ worktreeRoot: worktreeA });
		assert.equal(runtime.session!.messages.length, 0, "Reopening OMP in Worktree A must start fresh (no auto-resume)");
		assert.equal(cfgSessionWorktreeScope.get(runtime.settings!), "directory");

		// 3. /resume Current Folder lists Worktree A's previous session and excludes Worktree B's session
		const currentFolderListing = await SessionManager.listForPicker(
			worktreeA,
			runtime.sessionManager!.getSessionDir(),
			undefined,
			cfgSessionWorktreeScope.get(runtime.settings!),
			runtime.settings!,
		);
		const currentFolderSessions = await currentFolderListing.complete;
		assert.ok(
			currentFolderSessions.some((s: any) => s.id === sessionAId),
			`Expected Worktree A session (${sessionAId}) in Current Folder /resume`,
		);
		assert.ok(
			!currentFolderSessions.some((s: any) => s.id === sessionBId),
			`Worktree B session (${sessionBId}) must NOT appear in Worktree A Current Folder /resume`,
		);

		// 4. Tab ("View all") lists BOTH Worktree A and Worktree B sessions
		const allListing = await SessionManager.listAllForPicker(undefined, runtime.sessionManager!.getLaunchSessionDir());
		const allSessions = await allListing.complete;
		assert.ok(
			allSessions.some((s: any) => s.id === sessionAId),
			`Expected Worktree A session (${sessionAId}) in View all`,
		);
		assert.ok(
			allSessions.some((s: any) => s.id === sessionBId),
			`Expected Worktree B session (${sessionBId}) in View all`,
		);

		// 5. Direct startTUI(worktreeB) while TUI is running on worktreeA also flushes & isolates cleanly
		runtime.session!.agent.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Direct switch from A" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "user",
			content: [{ type: "text", text: "Direct switch from A" }],
			timestamp: Date.now(),
		});
		runtime.sessionManager!.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "Direct switch reply" }],
			api: "openai-completions",
			provider: "mock",
			model: "mock/model",
			usage: { input: 5, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 10, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
			stopReason: "stop",
			timestamp: Date.now(),
		});
		const directSessionAPath = runtime.sessionManager!.getSessionFile()!;
		await runtime.startTUI({ worktreeRoot: worktreeB });
		assert.equal(runtime.session!.messages.length, 0);
		assert.equal(runtime.status().worktreeRoot, worktreeB);
		assert.ok((vfsStore.readFileSync(directSessionAPath, "utf8") as string).includes("Direct switch from A"));

		await runtime.stopTUI(false);
		await runtime.dispose();
		modelRegistryShim.resetForTest();
	}

	// 7f. Concurrent stopTUI() + runtime.hydrate + sendPrompt coalesce teardown cleanly without using a disposed session
	{
		resetVfsForTest();
		resetVcsForTest();
		modelRegistryShim.resetForTest();
		setVfsTransport(null);

		const raceOmpRoot = "/var/mobile/Containers/Shared/AppGroup/race-test/omp";
		const raceWorktreeA = "/var/mobile/Containers/Shared/AppGroup/race-test/wt-a";
		const raceWorktreeB = "/var/mobile/Containers/Shared/AppGroup/race-test/wt-b";

		const raceRuntime = new OmpAgentRuntime({
			dark: true,
			columns: 80,
			rows: 24,
			transport: () => {},
		});
		setDefaultHostBridge(raceRuntime.bridge);
		await raceRuntime.init(wasmBytes);

		handleHostMessage({
			type: "runtime.hydrate",
			vfs: { ompConfigRoot: raceOmpRoot, worktreeRoot: raceWorktreeA, entries: [] },
		});
		await raceRuntime.startTUI({ worktreeRoot: raceWorktreeA });

		const oldSession = raceRuntime.session!;
		let disposeCount = 0;
		const origDispose = oldSession.dispose.bind(oldSession);
		oldSession.dispose = async () => {
			disposeCount += 1;
			return origDispose();
		};

		let releaseFlush!: () => void;
		const flushGate = new Promise<void>(resolve => {
			releaseFlush = resolve;
		});
		const origFlushVfs = raceRuntime.flushVfsWrites.bind(raceRuntime);
		let delayedOnce = false;
		raceRuntime.flushVfsWrites = async () => {
			if (!delayedOnce) {
				delayedOnce = true;
				await flushGate;
			}
			return origFlushVfs();
		};

		// Start stopTUI (enters slow flush), then fire concurrent runtime.hydrate + sendPrompt during the teardown flush window
		const stopPromise = raceRuntime.stopTUI(false);
		await new Promise(r => setTimeout(r, 10));
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: { ompConfigRoot: raceOmpRoot, worktreeRoot: raceWorktreeB, entries: [] },
		});
		const promptPromise = raceRuntime.sendPrompt({ prompt: "", worktreeRoot: raceWorktreeB });
		await new Promise(r => setTimeout(r, 10));

		releaseFlush();
		const [_, promptRes] = await Promise.all([stopPromise, promptPromise]);
		assert.deepEqual(promptRes, { text: "", error: null });
		assert.equal(disposeCount, 1, "Concurrent stopTUI + runtime.hydrate must coalesce into a single session dispose");
		assert.equal(oldSession.isDisposed, true);
		assert.ok(raceRuntime.session !== null && raceRuntime.session !== oldSession, "sendPrompt must obtain a fresh non-disposed session");
		assert.equal(raceRuntime.session!.isDisposed, false);
		assert.equal(raceRuntime.status().worktreeRoot, raceWorktreeB);

		// Also verify #handleRuntimeHydrated preserves session while a sendPrompt turn is pending (#pendingTurnReply != null)
		const activeSession = raceRuntime.session!;
		let releasePrompt!: () => void;
		const promptGate = new Promise<void>(resolve => {
			releasePrompt = resolve;
		});
		activeSession.prompt = async () => {
			await promptGate;
		};
		const inFlightTurn = raceRuntime.sendPrompt({ prompt: "Wait for turn", worktreeRoot: raceWorktreeB });
		await new Promise(r => setTimeout(r, 10));
		handleHostMessage({
			type: "runtime.hydrate",
			vfs: { ompConfigRoot: raceOmpRoot, worktreeRoot: raceWorktreeA, entries: [] },
		});
		await new Promise(r => setTimeout(r, 20));
		assert.equal(raceRuntime.session, activeSession, "runtime.hydrate must not tear down session while sendPrompt turn is pending");
		assert.equal(activeSession.isDisposed, false);
		releasePrompt();
		await inFlightTurn;

		raceRuntime.flushVfsWrites = origFlushVfs;
		await raceRuntime.stopTUI(false);
		await raceRuntime.dispose();
		modelRegistryShim.resetForTest();
	}

	// 7g. Bun.JSONL.parseChunk / parse parity & Buffer.copy hardening
	{
		assert.equal(typeof bunJsonlShim?.parseChunk, "function", "Expected bunJsonlShim.parseChunk export");
		assert.equal(typeof bunJsonlShim?.parse, "function", "Expected bunJsonlShim.parse export");

		assert.deepEqual(bunJsonlShim.parseChunk(""), { values: [], read: 0, done: true, error: null });
		assert.deepEqual(bunJsonlShim.parseChunk("   \n\t  "), { values: [], read: 0, done: true, error: null });
		assert.deepEqual(bunJsonlShim.parseChunk('{"a":1}\n{"b":2}\n'), {
			values: [{ a: 1 }, { b: 2 }],
			read: 15,
			done: true,
			error: null,
		});
		assert.deepEqual(bunJsonlShim.parseChunk('xxx{"a":1}\n{"b":2}\nyyy', 3, 19), {
			values: [{ a: 1 }, { b: 2 }],
			read: 18,
			done: true,
			error: null,
		});

		const utf8Bytes = new TextEncoder().encode('{"a":"é"}\n{"b":2}\n');
		assert.deepEqual(bunJsonlShim.parseChunk(utf8Bytes), {
			values: [{ a: "é" }, { b: 2 }],
			read: utf8Bytes.byteLength - 1,
			done: true,
			error: null,
		});
		const partialBytes = new TextEncoder().encode('xxx{"a":"é"}\n{"b":2}\n');
		assert.deepEqual(bunJsonlShim.parseChunk(partialBytes, 3, 15), {
			values: [{ a: "é" }],
			read: 13,
			done: false,
			error: null,
		});

		// Truncated object, string, and primitive tokens return done=false, error=null
		assert.deepEqual(bunJsonlShim.parseChunk('{"a":1}\n{"b":'), {
			values: [{ a: 1 }],
			read: 7,
			done: false,
			error: null,
		});
		assert.deepEqual(bunJsonlShim.parseChunk('{"a":"unterm'), {
			values: [],
			read: 0,
			done: false,
			error: null,
		});
		assert.deepEqual(bunJsonlShim.parseChunk("tru"), {
			values: [],
			read: 0,
			done: false,
			error: null,
		});

		// Multiline JSON and escaped quotes
		assert.deepEqual(bunJsonlShim.parseChunk('{\n  "a": "x\\"}y"\n}\n{"b":2}\n'), {
			values: [{ a: 'x"}y' }, { b: 2 }],
			read: 26,
			done: true,
			error: null,
		});

		// Same-line adjacent objects produce SyntaxError after first value
		const adjacent = bunJsonlShim.parseChunk('{"a":1}{"b":2}\n');
		assert.deepEqual(adjacent.values, [{ a: 1 }]);
		assert.equal(adjacent.read, 7);
		assert.equal(adjacent.done, false);
		assert.ok(adjacent.error instanceof SyntaxError);

		const adjacentSpaced = bunJsonlShim.parseChunk('{"a":1} {"b":2}\n');
		assert.deepEqual(adjacentSpaced.values, [{ a: 1 }]);
		assert.equal(adjacentSpaced.read, 7);
		assert.equal(adjacentSpaced.done, false);
		assert.ok(adjacentSpaced.error instanceof SyntaxError);

		// Malformed line stops parseChunk with SyntaxError after valid prefix
		const malformed = bunJsonlShim.parseChunk('{"a":1}\n{bad}\n{"b":2}\n');
		assert.deepEqual(malformed.values, [{ a: 1 }]);
		assert.equal(malformed.read, 7);
		assert.equal(malformed.done, false);
		assert.ok(malformed.error instanceof SyntaxError);

		// parse() returns values and throws on error or truncated input
		assert.deepEqual(bunJsonlShim.parse('{"a":1}\n{"b":2}\n'), [{ a: 1 }, { b: 2 }]);
		assert.throws(() => bunJsonlShim.parse('{"a":1}\n{bad}\n'), SyntaxError);
		assert.throws(() => bunJsonlShim.parse('{"a":'), SyntaxError);

		// Ensure Buffer.copy works for ConcatSink streaming buffers (including BufferShim)
		const { BufferShim } = await import("./shims/node-buffer");
		const srcBuf = BufferShim.from("hello world", "utf8");
		const dstBuf = BufferShim.alloc(8, 0x2e);
		const copied = srcBuf.copy(dstBuf, 2, 6, 11);
		assert.equal(copied, 5);
		assert.equal(dstBuf.toString("utf8"), "..world.");
	}

	// 7h. Pre-hydration rejected /workspace/.omp/agent/sessions RPC must not wipe hydrated session files
	{
		resetVfsForTest();
		const capturedMsgs: Array<Record<string, unknown>> = [];
		setVfsTransport(msg => {
			capturedMsgs.push(msg as unknown as Record<string, unknown>);
		});
		setVfsErrorHandler(() => {});

		// Emit a pre-hydration mkdir under the default /workspace/.omp alias
		vfsStore.mkdirSync("/workspace/.omp/agent/sessions", { recursive: true });
		await flushVfsWrites();
		const preHydrateMkdir = capturedMsgs.find(
			m => m.type === "vfs.mkdir" && m.path === "/workspace/.omp/agent/sessions",
		);
		assert.ok(preHydrateMkdir && typeof preHydrateMkdir.requestId === "string", "Expected pre-hydration mkdir requestId");

		const realOmpRoot = "/private/var/mobile/Containers/Shared/AppGroup/ALIAS/VibeArborInternal.noindex/omp";
		const realWorktree = "/private/var/mobile/Containers/Shared/AppGroup/ALIAS/Repos/demo";
		const sessionFilePath = `${realOmpRoot}/agent/sessions/--private-var-mobile-Containers-Shared-AppGroup-ALIAS-Repos-demo--/2027-01-02T00-00-00-000Z_11111111-1111-4111-8111-111111111111.jsonl`;
		const sessionContent =
			'{"type":"session","version":3,"id":"11111111-1111-4111-8111-111111111111","timestamp":"2027-01-02T00:00:00.000Z","cwd":"/private/var/mobile/Containers/Shared/AppGroup/ALIAS/Repos/demo"}\n';

		handleHostMessage({
			type: "runtime.hydrate",
			vfs: {
				ompConfigRoot: realOmpRoot,
				worktreeRoot: realWorktree,
				entries: [
					{
						path: sessionFilePath,
						isDirectory: false,
						contentBase64: Buffer.from(sessionContent, "utf8").toString("base64"),
						size: Buffer.byteLength(sessionContent, "utf8"),
						mtimeMs: Date.now(),
					},
				],
			},
		});
		assert.ok(vfsStore.existsSync(sessionFilePath), "Hydrated session file must exist before stale error");

		// Simulate Swift rejecting the pre-hydration /workspace/.omp/agent/sessions mkdir with EACCES
		handleVfsResult({
			type: "vfs.result",
			requestId: preHydrateMkdir.requestId,
			ok: false,
			code: "EACCES",
			denied: true,
			error: "Path access denied",
		});

		assert.ok(
			vfsStore.existsSync(sessionFilePath),
			"Rejected pre-hydration /workspace/.omp/agent/sessions must NOT invalidate hydrated real ompConfigRoot session files",
		);
		setVfsErrorHandler(null);
	}

	// 7i. 19.9.2 desktop & Stencil/media stubs remain safely disabled on iPadOS
	{
		const domainStub = await import("./shims/stubs/domain-desktop-stub.ts");
		assert.equal(domainStub.TOUCH_HOOK_ENV, "PI_TOUCH_HOOK");

		const utilsStub = await import("./shims/stubs/utils-desktop-stub.ts");
		const forgeErr = new utilsStub.ForgeCliError("missing", "cli_missing");
		assert.equal(forgeErr instanceof Error, true);
		assert.equal(forgeErr.name, "ForgeCliError");
		assert.equal(forgeErr.code, "cli_missing");

		const stencilMediaStub = await import("./shims/stubs/stencil-media-stub.ts");
		assert.equal(stencilMediaStub.peekStencilAuth().status, "missing");
		assert.equal(stencilMediaStub.ternStencilTokenState().state, "absent");
		assert.equal(await stencilMediaStub.ternStencilToken(), null);
		const media = stencilMediaStub.mediaAvailability();
		assert.equal(media.image, undefined);
		assert.deepEqual(media.speechTts, []);
		assert.deepEqual(media.speechStt, []);
		assert.equal(media.openrouterVideo, false);
		assert.deepEqual(media.kinds, []);
		assert.equal(stencilMediaStub.createMediaPrelude().enabled(), false);
	}

	console.log("[7/7] Track C: Bun.Glob + VfsFileHandle.readLines & lazy-load + agentDir/getSessionsDir + /resume lifecycle OK");
}

console.log(`OMP_BUNDLE_SIZE_BYTES=${bundleFile.size}`);
console.log("OMP_IOS_BUNDLE_TEST_PASS");
