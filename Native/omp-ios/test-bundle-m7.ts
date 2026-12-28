import * as assert from "node:assert/strict";
import * as path from "node:path";

const REPO_ROOT = path.resolve(import.meta.dir, "../..");
const OUT_DIR = path.join(REPO_ROOT, "Native/build/OmpRuntime-M7");
const BUNDLE_PATH = path.join(OUT_DIR, "omp-ios-m7.bundle.js");
const INDEX_PATH = path.join(OUT_DIR, "index.html");
const WASM_PATH = path.join(OUT_DIR, "pi_natives.wasm32-wasip1.wasm");

// 1. Confirm static M7 artifacts exist and import headless M7 bundle.
const bundleFile = Bun.file(BUNDLE_PATH);
const indexFile = Bun.file(INDEX_PATH);
const wasmFile = Bun.file(WASM_PATH);
assert.ok(await bundleFile.exists(), `Missing M7 bundle at ${BUNDLE_PATH}`);
assert.ok(await indexFile.exists(), `Missing index.html at ${INDEX_PATH}`);
assert.ok(await wasmFile.exists(), `Missing wasm at ${WASM_PATH}`);
console.log(
	`[1/5] M7 artifacts OK (bundle=${(bundleFile.size / 1024).toFixed(1)} KiB / ${(bundleFile.size / 1024 / 1024).toFixed(2)} MiB / ${bundleFile.size} bytes, wasm=${(wasmFile.size / 1024 / 1024).toFixed(2)} MiB)`,
);

const mod = await import(BUNDLE_PATH);
const {
	AgentSession,
	AgentStorage,
	BUILTIN_SLASH_COMMANDS,
	HistoryStorage,
	MCPManager,
	OmpAgentRuntime,
	SessionIndex,
	SessionManager,
	Settings,
	StatusLineHost,
	applyExternalChange,
	flushOmpStores,
	flushVfsWrites,
	handleHostMessage,
	handleVfsResult,
	hydrateOmpKV,
	hydrateVfs,
	loadSkills,
	resetVfsForTest,
	setOmpStoreTransport,
	setVfsBridgeConfig,
	setVfsErrorHandler,
	setVfsRootAliases,
	setVfsSyncFallback,
	setVfsTransport,
	statusLineHost,
	vfsStore,
} = mod;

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
assert.equal(typeof OmpAgentRuntime, "function", "Expected OmpAgentRuntime export");
console.log(`[2/5] M7 headless exports verified (slashCommands=${BUILTIN_SLASH_COMMANDS.length})`);

// 2. Test 3-Layer VFS: hydration, external changes, virtual FD table, Layer 2 fallback, Layer 3 coalesced write-through.
resetVfsForTest();
const vfsRpcs: Array<Record<string, unknown>> = [];
setVfsTransport((msg: Record<string, unknown>) => {
	vfsRpcs.push(msg);
});

hydrateVfs({
	dirs: ["/workspace/project", "/workspace/sessions"],
	files: {
		"/workspace/project/README.md": "# VibeArbor M7\n",
	},
});
assert.equal(vfsStore.readFileSync("/workspace/project/README.md", "utf8"), "# VibeArbor M7\n");

applyExternalChange("/workspace/project/ext.txt", { kind: "file", content: "external" });
assert.equal(vfsStore.readFileSync("/workspace/project/ext.txt", "utf8"), "external");
assert.equal(vfsRpcs.length, 0, "applyExternalChange must not emit write-through RPCs");
applyExternalChange("/workspace/project/ext.txt", null);
assert.equal(vfsStore.existsSync("/workspace/project/ext.txt"), false);

// Layer 2 fallback without XMLHttpRequest
setVfsSyncFallback((op: string, normPath: string) => {
	if (op === "read" && normPath === "/workspace/project/lazy.txt") {
		return { found: true, kind: "file", content: "lazy-loaded" };
	}
	return null;
});
assert.equal(vfsStore.readFileSync("/workspace/project/lazy.txt", "utf8"), "lazy-loaded");
setVfsSyncFallback(null);

// Virtual FD table + optimistic coalesced write-through
vfsStore.mkdirSync("/workspace/project/logs", { recursive: true });
const fd = vfsStore.openSync("/workspace/project/logs/app.log", "w+");
const enc = new TextEncoder();
const dec = new TextDecoder();
assert.equal(vfsStore.writeSync(fd, enc.encode("line1\n")), 6);
assert.equal(vfsStore.writeSync(fd, "line2\n"), 6);
const fstat = vfsStore.fstatSync(fd);
assert.equal(fstat.size, 12);
assert.equal(fstat.isFile(), true);
const fstatBig = vfsStore.fstatSync(fd, { bigint: true });
assert.equal(fstatBig.size, 12n);
const readBuf = new Uint8Array(12);
assert.equal(vfsStore.readSync(fd, readBuf, 0, 12, 0), 12);
assert.equal(dec.decode(readBuf), "line1\nline2\n");
vfsStore.fsyncSync(fd);
vfsStore.closeSync(fd);
await flushVfsWrites();
assert.ok(vfsRpcs.some(r => r.type === "vfs.mkdir" && r.path === "/workspace/project/logs"), "Expected vfs.mkdir RPC");
assert.ok(
	vfsRpcs.some(r => (r.type === "vfs.write" || r.type === "vfs.append") && r.path === "/workspace/project/logs/app.log"),
	"Expected vfs.write/vfs.append RPC for app.log",
);
console.log(`[3/5] VFS Layer 1/2/3 & virtual FD table OK (rpcs=${vfsRpcs.length})`);

// 3. Test SessionManager JSONL create / append / flush / reload round-trip via VFS.
vfsRpcs.length = 0;
const sm1 = SessionManager.create("/workspace/project", "/workspace/sessions");
sm1.appendMessage({
	role: "user",
	content: [{ type: "text", text: "Hello M7 VFS!" }],
	timestamp: Date.now(),
});
sm1.appendMessage({
	role: "assistant",
	content: [{ type: "text", text: "Hi from real SessionManager!" }],
	api: "openai-completions",
	provider: "mock",
	model: "mock/model",
	usage: {
		input: 10,
		output: 5,
		cacheRead: 0,
		cacheWrite: 0,
		totalTokens: 15,
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
	},
	stopReason: "stop",
	timestamp: Date.now(),
});
await sm1.setSessionName("M7 Proof Session");
await sm1.flush();
await flushVfsWrites();

const sessionFile = sm1.getSessionFile();
assert.ok(sessionFile && vfsStore.existsSync(sessionFile), `Expected session JSONL file in VFS at ${sessionFile}`);
assert.ok(vfsRpcs.some(r => r.path === sessionFile), "Expected VFS write-through RPC for session JSONL file");

const sm2 = await SessionManager.open(sessionFile, "/workspace/sessions");
assert.equal(sm2.getSessionId(), sm1.getSessionId());
const reloadedEntries = sm2.getEntries();
assert.ok(reloadedEntries.some((e: any) => e.type === "message" && e.message?.role === "user"), "Expected reloaded user message");
assert.ok(reloadedEntries.some((e: any) => e.type === "message" && e.message?.role === "assistant"), "Expected reloaded assistant message");
assert.equal(sm2.getSessionName(), "M7 Proof Session", "Expected reloaded session name");
assert.ok(
	reloadedEntries.some((e: any) => e.title === "M7 Proof Session"),
	"Expected reloaded title entry",
);
console.log(`[4/5] SessionManager JSONL VFS round-trip OK (entries=${reloadedEntries.length}, file=${sessionFile})`);

// 4. Test Settings + AgentStorage + HistoryStorage + SessionIndex KV hydrate / mutate / flush round-trips.
const kvRpcs: Array<Record<string, unknown>> = [];
setOmpStoreTransport((msg: Record<string, unknown>) => {
	kvRpcs.push(msg);
});

const futureSec = Math.floor(Date.now() / 1000) + 3600;
hydrateOmpKV({
	agent: {
		modelUsage: { "mock/a": 100 },
		cache: { hydratedKey: { value: "hydratedVal", expiresAtSec: futureSec } },
	},
	history: [{ id: 1, prompt: "hydrated prompt", created_at: 1000, cwd: "/workspace/project", useCount: 1 }],
	sessionIndex: { titles: { "s-hydrated": "Hydrated Session" } },
});

const agentStorage = await AgentStorage.open();
assert.equal(agentStorage.getCache("hydratedKey"), "hydratedVal");
assert.deepEqual(agentStorage.getModelUsageOrder(), ["mock/a"]);
assert.deepEqual(await agentStorage.listAuthCredentials(), []);

agentStorage.recordModelUsage("mock/b");
assert.equal(agentStorage.getModelUsageOrder()[0], "mock/b");
agentStorage.recordUsage("command", "help");
assert.equal(agentStorage.listUsage("command").get("help")?.count, 1);
await agentStorage.recordModelPerf("mock/b", { outputTokens: 120, durationMs: 600, ttftMs: 50 });
const perf = agentStorage.getModelPerf().get("mock/b");
assert.ok(perf && perf.tps === 200 && perf.ttftMs === 50, `Unexpected model perf: ${JSON.stringify(perf)}`);
assert.equal(agentStorage.claimNotice("notice-1", Date.now() + 60_000), true);
assert.equal(agentStorage.claimNotice("notice-1", Date.now() + 60_000), false);
agentStorage.setCache("k2", "v2", futureSec);
assert.equal(agentStorage.getCache("k2"), "v2");

const isoSettings = Settings.isolated({ "compaction.enabled": false }, { storage: agentStorage });
assert.equal(isoSettings.getStorage(), agentStorage);
const roSettings = await Settings.loadReadOnly({ cwd: "/workspace/project", agentDir: "/workspace/.omp/agent" });
assert.ok(roSettings, "Expected Settings.loadReadOnly to resolve cleanly over VFS");

hydrateVfs({
	dirs: ["/workspace/.omp/agent"],
	files: {
		"/workspace/.omp/agent/config.yml": "compaction:\n  enabled: false\n",
	},
});
const loadedSettings = await Settings.loadIsolated({ cwd: "/workspace/project", agentDir: "/workspace/.omp/agent" });
assert.equal(
	(loadedSettings.getGlobalSettings() as any)?.compaction?.enabled,
	false,
	"Expected Settings.loadIsolated to parse YAML config.yml from VFS",
);

const syncedMeta = SessionIndex.syncSessionIndexFromJsonl(sessionFile);
assert.equal(syncedMeta.sessionId, sm1.getSessionId());
assert.equal(syncedMeta.title, "M7 Proof Session");

const history = HistoryStorage.open();
assert.equal(history.getRecent(5)[0]?.prompt, "hydrated prompt");
for (let i = 0; i < 505; i++) {
	await history.add(`prompt-${i}`, "/workspace/project", sm1.getSessionId());
}
const recentAll = history.getRecent(600);
assert.equal(recentAll.length, 500, "HistoryStorage ring buffer must cap at 500 entries");
assert.equal(recentAll[0]?.prompt, "prompt-504");
assert.ok(history.search("prompt-504", 5).length === 1);

assert.equal(SessionIndex.lookupSessionTitle("s-hydrated"), "Hydrated Session");
SessionIndex.recordSessionTitle(sm1.getSessionId(), "Indexed M7 Session");
assert.equal(SessionIndex.lookupSessionTitle(sm1.getSessionId()), "Indexed M7 Session");

await flushOmpStores();
assert.ok(kvRpcs.some(r => r.type === "ompStore.set" && r.store === "agent" && r.namespace === "agent"), "Expected ompStore.set with store+namespace=agent");
assert.ok(kvRpcs.some(r => r.type === "ompStore.set" && r.store === "history" && r.namespace === "history"), "Expected ompStore.set with store+namespace=history");
assert.ok(kvRpcs.some(r => r.type === "ompStore.delete" && r.store === "history" && r.namespace === "history"), "Expected ompStore.delete with store+namespace=history");
assert.ok(kvRpcs.some(r => r.type === "ompStore.set" && r.store === "sessionIndex" && r.namespace === "sessionIndex"), "Expected ompStore.set with store+namespace=sessionIndex");

console.log(
	`[5/6] Settings + AgentStorage + HistoryStorage (cap=500) + SessionIndex KV round-trip OK (kvRpcs=${kvRpcs.length})`,
);

// 5. M7.1-Fix-A Regression Suite: exact Swift payload shapes, Layer 2 XHR JSON protocol, FD/rename safety, vfs.result errors, bridgeToken guard.
{
	resetVfsForTest();
	SessionIndex.resetSessionIndexForTest();
	vfsRpcs.length = 0;
	kvRpcs.length = 0;

	const prevXHR = (globalThis as any).XMLHttpRequest;
	let xhrCalls: Array<{ op: string; path: string; token: string }> = [];
	const toB64 = (s: string) => Buffer.from(s, "utf8").toString("base64");
	const fromB64Url = (s: string) => {
		const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
		return Buffer.from(s.replace(/-/g, "+").replace(/_/g, "/") + pad, "base64").toString("utf8");
	};

	// 5a. Empty bridgeToken must fire ZERO Layer 2 XHR calls.
	(globalThis as any).XMLHttpRequest = class MockXHR {
		#headers = new Map<string, string>();
		#url = "";
		status = 404;
		responseText = "";
		open(_method: string, url: string) {
			this.#url = url;
		}
		setRequestHeader(k: string, v: string) {
			this.#headers.set(k.toLowerCase(), v);
		}
		send() {
			const op = this.#url.split("/").pop() ?? "";
			const p = fromB64Url(this.#headers.get("x-va-vfs-path") ?? "");
			const token = this.#headers.get("x-va-bridge-token") ?? "";
			xhrCalls.push({ op, path: p, token });
			this.status = 404;
		}
	};
	setVfsBridgeConfig({ token: "" });
	assert.equal(vfsStore.existsSync("/workspace/unauthenticated.txt"), false);
	assert.equal(xhrCalls.length, 0, "Empty bridgeToken must cause zero Layer 2 XHR calls");

	// 5b. runtime.hydrate with exact Swift OmpVfsBridge + VibeArborDatabase.loadAllOmpKV() payload shapes.
	const realWorktree = "/var/mobile/Containers/Shared/AppGroup/app/worktrees/demo";
	const realOmpRoot = "/var/mobile/Containers/Shared/AppGroup/app/omp";
	const cfgYaml = "theme: dark\n";
	const readmeText = "# Swift Hydrated\n";

	assert.equal(typeof (globalThis as any).__vaOmpReceive, "function", "Expected globalThis.__vaOmpReceive installed");
	handleHostMessage({
		type: "runtime.hydrate",
		vfs: {
			ompConfigRoot: realOmpRoot,
			worktreeRoot: realWorktree,
			bridgeToken: "swift-csprng-token-123",
			entries: [
				{ path: realOmpRoot, relativePath: "", rootKind: "ompConfig", isDirectory: true, size: 0, mtimeMs: 1000 },
				{ path: `${realOmpRoot}/agent`, relativePath: "agent", rootKind: "ompConfig", isDirectory: true, size: 0, mtimeMs: 1000 },
				{
					path: `${realOmpRoot}/agent/config.yml`,
					relativePath: "agent/config.yml",
					rootKind: "ompConfig",
					isDirectory: false,
					size: cfgYaml.length,
					mtimeMs: 1000,
					contentBase64: toB64(cfgYaml),
				},
				{ path: realWorktree, relativePath: "", rootKind: "worktree", isDirectory: true, size: 0, mtimeMs: 1000 },
				{
					path: `${realWorktree}/README.md`,
					relativePath: "README.md",
					rootKind: "worktree",
					isDirectory: false,
					size: readmeText.length,
					mtimeMs: 1000,
					contentBase64: toB64(readmeText),
				},
			],
		},
		ompKV: {
			agent: {
				"modelUsage:mock/b": "100",
				"cache:ck1": JSON.stringify({ value: "cv1", expiresAtSec: futureSec }),
			},
			history: {
				// Intentionally lexicographical order ("entry:10" before "entry:2") matching SQLite ORDER BY key ASC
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

	// Verify root aliasing: virtual /workspace and /workspace/.omp read real hydrated files & write to canonical real paths
	assert.equal(vfsStore.readFileSync("/workspace/.omp/agent/config.yml", "utf8"), cfgYaml);
	assert.equal(vfsStore.readFileSync("/workspace/README.md", "utf8"), readmeText);
	vfsStore.writeFileSync("/workspace/new-file.txt", "hello-real-root");
	await flushVfsWrites();
	const realRootWrite = vfsRpcs.find(r => r.type === "vfs.write" && r.path === `${realWorktree}/new-file.txt`);
	assert.ok(realRootWrite && typeof realRootWrite.requestId === "string", "Expected write to resolve alias to realWorktree and attach requestId");

	// Verify dirLoaded: readdirSync on hydrated realWorktree must not fire Layer 2 XHR
	xhrCalls.length = 0;
	const hydratedEntries = vfsStore.readdirSync("/workspace");
	assert.ok(hydratedEntries.includes("README.md"));
	assert.equal(xhrCalls.length, 0, "Hydrated dir must not fire redundant readdir XHR");

	// Verify flat ompKV decoding & numeric history sorting ([2, 10])
	assert.equal(agentStorage.getCache("ck1"), "cv1");
	assert.ok(agentStorage.getModelUsageOrder().includes("mock/b"));
	const histRecent = history.getRecent(10);
	assert.deepEqual(
		histRecent.map(e => e.id),
		[10, 2],
		"Expected numeric history sort [2, 10] so getRecent returns [10, 2]",
	);
	assert.equal(SessionIndex.lookupSessionTitle("s1"), "Name");
	assert.equal(SessionIndex.listSessionRecaps({ sessionIds: ["s1"] }).length, 1, "Expected duplicate recaps deduplicated on hydration");

	// Re-hydration replaces/deduplicates recaps & recap key uses unique timestamp+seq
	SessionIndex.recordSessionRecap("s1", realWorktree, "Recap A");
	SessionIndex.recordSessionRecap("s1", realWorktree, "Recap B");
	await flushOmpStores();
	const recapSets = kvRpcs.filter(r => r.type === "ompStore.set" && r.namespace === "sessionIndex" && String(r.key).startsWith("recap:s1:"));
	assert.equal(recapSets.length, 2);
	assert.notEqual(recapSets[0]?.key, recapSets[1]?.key, "Recap keys must be unique");
	handleHostMessage({
		type: "runtime.hydrate",
		ompKV: {
			sessionIndex: {
				"recap:s1:1": JSON.stringify({ sessionId: "s1", cwd: realWorktree, recap: "Initial recap", createdAt: 100 }),
			},
		},
	});
	assert.equal(SessionIndex.listSessionRecaps({ sessionIds: ["s1"] }).length, 1, "Re-hydration must replace/deduplicate sessionRecaps");

	// 5c. Mock Layer 2 sync XHR: stat -> read .json, readdir withFileTypes preserving subdirs, realpath { path }
	const jsonPayload = '{"key":"value","nested":[1,2,3]}';
	const jsonPath = `${realWorktree}/package.json`;
	const subdirPath = `${realWorktree}/sub`;
	(globalThis as any).XMLHttpRequest = class MockSwiftBridgeXHR {
		#headers = new Map<string, string>();
		#url = "";
		status = 404;
		responseText = "";
		open(_method: string, url: string) {
			this.#url = url;
		}
		setRequestHeader(k: string, v: string) {
			this.#headers.set(k.toLowerCase(), v);
		}
		send() {
			const op = this.#url.split("/").pop() ?? "";
			const p = fromB64Url(this.#headers.get("x-va-vfs-path") ?? "");
			const token = this.#headers.get("x-va-bridge-token") ?? "";
			xhrCalls.push({ op, path: p, token });
			assert.equal(token, "swift-csprng-token-123");

			if (op === "stat" && p === jsonPath) {
				this.status = 200;
				this.responseText = JSON.stringify({
					isFile: true,
					isDirectory: false,
					isSymbolicLink: false,
					size: jsonPayload.length,
					mode: 0o100644,
					mtimeMs: 5000,
				});
				return;
			}
			if (op === "read" && p === jsonPath) {
				this.status = 200;
				this.responseText = JSON.stringify({
					found: true,
					kind: "file",
					contentBase64: toB64(jsonPayload),
					size: jsonPayload.length,
					mtimeMs: 5000,
					mode: 0o644,
				});
				return;
			}
			if (op === "readdir" && p === subdirPath) {
				this.status = 200;
				this.responseText = JSON.stringify({
					entries: ["nestedDir", "child.txt", "sym"],
					withFileTypes: [
						{ name: "nestedDir", isFile: false, isDirectory: true, isSymbolicLink: false },
						{ name: "child.txt", isFile: true, isDirectory: false, isSymbolicLink: false },
						{ name: "sym", isFile: false, isDirectory: false, isSymbolicLink: true },
					],
				});
				return;
			}
			if (op === "realpath" && p === `${realWorktree}/alias-link`) {
				this.status = 200;
				this.responseText = JSON.stringify({ path: `${realWorktree}/README.md` });
				return;
			}
			this.status = 404;
			this.responseText = JSON.stringify({ code: "ENOENT", error: "Not found" });
		}
	};

	xhrCalls.length = 0;
	const stJson = vfsStore.statSync("/workspace/package.json")!;
	assert.equal(stJson.isFile(), true);
	assert.equal(stJson.size, jsonPayload.length);
	const readJson = vfsStore.readFileSync("/workspace/package.json", "utf8");
	assert.equal(readJson, jsonPayload, "statSync followed by readFileSync must trigger Layer 2 read and return real JSON bytes, not NULs");
	assert.deepEqual(
		xhrCalls.map(c => c.op),
		["stat", "read"],
	);

	// readdir withFileTypes preserving subdirectories & symlinks
	xhrCalls.length = 0;
	const dirents = vfsStore.readdirSync("/workspace/sub", { withFileTypes: true }) as Array<{
		name: string;
		isDirectory(): boolean;
		isFile(): boolean;
		isSymbolicLink(): boolean;
	}>;
	const nestedDirent = dirents.find(d => d.name === "nestedDir");
	const childDirent = dirents.find(d => d.name === "child.txt");
	const symDirent = dirents.find(d => d.name === "sym");
	assert.ok(nestedDirent?.isDirectory(), "Expected nestedDir preserved as directory");
	assert.ok(childDirent?.isFile(), "Expected child.txt preserved as file");
	assert.ok(symDirent?.isSymbolicLink(), "Expected sym preserved as symlink");
	// Second readdir on /workspace/sub should NOT fire XHR because dirLoaded === true
	const callsBeforeSecondReaddir = xhrCalls.length;
	vfsStore.readdirSync("/workspace/sub");
	assert.equal(xhrCalls.length, callsBeforeSecondReaddir, "Loaded dir must not fire redundant readdir XHR");

	// realpathSync reading { path }
	assert.equal(vfsStore.realpathSync("/workspace/alias-link"), `${realWorktree}/README.md`);

	// 5d. vfs.result error handling + vfs.externalChange via handleHostMessage
	const vfsErrors: Array<Record<string, unknown>> = [];
	setVfsErrorHandler(err => vfsErrors.push(err as unknown as Record<string, unknown>));
	vfsRpcs.length = 0;
	vfsStore.writeFileSync("/workspace/.env", "SECRET=1");
	await flushVfsWrites();
	const envWriteReq = vfsRpcs.find(r => r.type === "vfs.write" && r.path === `${realWorktree}/.env`);
	assert.ok(envWriteReq?.requestId, "Expected requestId on vfs.write");
	assert.equal(vfsStore.existsSync("/workspace/.env"), true);
	handleHostMessage({
		type: "vfs.result",
		requestId: envWriteReq!.requestId,
		ok: false,
		code: "EACCES",
		denied: true,
		sensitive: true,
		error: "Access to sensitive file '.env' is denied.",
	});
	assert.equal(vfsErrors.length, 1);
	assert.equal(vfsErrors[0]?.code, "EACCES");
	assert.equal(vfsStore.existsSync("/workspace/.env"), false, "Failed vfs.result must invalidate optimistic node");
	setVfsErrorHandler(null);

	handleHostMessage({
		type: "vfs.externalChange",
		path: `${realWorktree}/from-swift.txt`,
		entry: { isDirectory: false, contentBase64: toB64("swift-pushed") },
	});
	assert.equal(vfsStore.readFileSync("/workspace/from-swift.txt", "utf8"), "swift-pushed");

	// 5e. FD bounds, writeFileSync(fd), renameSync self-descendant, overwritten target cleanup, open FD path update, unsupported ops
	vfsStore.mkdirSync("/workspace/a/sub", { recursive: true });
	vfsStore.writeFileSync("/workspace/a/sub/f.txt", "hello");
	assert.throws(() => vfsStore.renameSync("/workspace/a", "/workspace/a/b"), (err: any) => err?.code === "EINVAL");

	vfsStore.mkdirSync("/workspace/target", { recursive: true });
	vfsStore.writeFileSync("/workspace/target/stale.txt", "old");
	const openInA = vfsStore.openSync("/workspace/a/sub/f.txt", "a+");
	vfsStore.renameSync("/workspace/a", "/workspace/target");
	assert.equal(vfsStore.existsSync("/workspace/target/stale.txt"), false, "Overwritten target dir old children must be removed");
	assert.equal(vfsStore.readFileSync("/workspace/target/sub/f.txt", "utf8"), "hello");

	// writeFileSync(fd, ...) honors appendOnly/position & updates renamed FD path
	vfsRpcs.length = 0;
	vfsStore.writeFileSync(openInA, "-world");
	assert.equal(vfsStore.readFileSync(openInA, "utf8"), "hello-world");
	await flushVfsWrites();
	assert.ok(
		vfsRpcs.some(r => r.path === `${realWorktree}/target/sub/f.txt`),
		"Open FD inside renamed directory must emit writes to new path",
	);

	// Bounds checks on readSync / writeSync
	const tmpBuf = new Uint8Array(8);
	assert.throws(() => vfsStore.readSync(openInA, tmpBuf, -1, 4), RangeError);
	assert.throws(() => vfsStore.readSync(openInA, tmpBuf, 0, -1), RangeError);
	assert.throws(() => vfsStore.readSync(openInA, tmpBuf, 0, 4, -1), (err: any) => err?.code === "EINVAL");
	assert.throws(() => vfsStore.writeSync(openInA, tmpBuf, -1, 4), RangeError);
	assert.throws(() => vfsStore.writeSync(openInA, tmpBuf, 0, -1), RangeError);
	assert.throws(() => vfsStore.writeSync(openInA, tmpBuf, 0, 4, -1), (err: any) => err?.code === "EINVAL");
	vfsStore.closeSync(openInA);

	// Unsupported symlink/link reject locally without vfs.asyncOp; chmodSync updates virtual mode without RPC
	vfsRpcs.length = 0;
	assert.throws(() => vfsStore.symlinkSync("target", "/workspace/sym2"), (err: any) => err?.code === "ENOSYS");
	assert.throws(() => vfsStore.linkSync("/workspace/target/sub/f.txt", "/workspace/hard2"), (err: any) => err?.code === "ENOSYS");
	vfsStore.chmodSync("/workspace/target/sub/f.txt", 0o755);
	assert.equal((vfsStore.statSync("/workspace/target/sub/f.txt")!.mode & 0o777), 0o755);
	await flushVfsWrites();
	assert.equal(vfsRpcs.some(r => r.type === "vfs.asyncOp"), false, "Unsupported symlink/link/chmod must not emit vfs.asyncOp");

	(globalThis as any).XMLHttpRequest = prevXHR;
	console.log("[6/6] M7.1-Fix-A regression checks OK (hydrate/aliasing, Layer 2 JSON+contentLoaded, FD/rename, vfs.result, bridgeToken guard)");
}

console.log(`M7_BUNDLE_SIZE_BYTES=${bundleFile.size}`);
console.log("OMP_IOS_M7_PHASE1_PASS");
