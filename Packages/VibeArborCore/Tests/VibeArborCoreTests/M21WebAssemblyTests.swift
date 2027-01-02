import Darwin
import Foundation
import JavaScriptCore
import Testing
@testable import VibeArborCore

// MARK: - In-Memory Fake Engine for Unit Testing `WebAssemblyBridge`

private final class FakeCompiledModule: WebAssemblyCompiledModule, @unchecked Sendable {
    let rawBytes: Data
    let importDescs: [WasmImportDescriptor]
    let exportDescs: [WasmExportDescriptor]
    let customSectionMap: [String: [Data]]

    init(
        rawBytes: Data,
        imports: [WasmImportDescriptor] = [],
        exports: [WasmExportDescriptor] = [],
        customSections: [String: [Data]] = [:]
    ) {
        self.rawBytes = rawBytes
        self.importDescs = imports
        self.exportDescs = exports
        self.customSectionMap = customSections
    }

    func imports() -> [WasmImportDescriptor] { importDescs }
    func exports() -> [WasmExportDescriptor] { exportDescs }
    func customSections(named name: String) -> [Data] { customSectionMap[name] ?? [] }
}

private final class FakeWasmStoreSession: WebAssemblyStoreSession, @unchecked Sendable {
    private final class MemBuffer {
        var bytes: UnsafeMutablePointer<UInt8>
        var retiredBuffers: [UnsafeMutablePointer<UInt8>] = []
        var byteLength: Int
        var currentPages: UInt32
        var maxPages: UInt32?
        var generation: UInt64 = 0

        init(pages: UInt32, maxPages: UInt32?) {
            let len = Int(pages) * 65536
            self.bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, len))
            if len > 0 {
                self.bytes.initialize(repeating: 0, count: len)
            }
            self.byteLength = len
            self.currentPages = pages
            self.maxPages = maxPages
        }

        deinit {
            bytes.deallocate()
            for ptr in retiredBuffers {
                ptr.deallocate()
            }
        }

        func grow(by delta: UInt32) -> Int32? {
            let (newPages, overflow) = currentPages.addingReportingOverflow(delta)
            if overflow || newPages > 65_536 {
                return nil
            }
            if let maxPages, newPages > maxPages {
                return nil
            }
            let prev = Int32(currentPages)
            if delta > 0 {
                let newLen = Int(newPages) * 65536
                let newPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, newLen))
                newPtr.initialize(repeating: 0, count: newLen)
                if byteLength > 0 {
                    newPtr.initialize(from: bytes, count: byteLength)
                }
                retiredBuffers.append(bytes)
                bytes = newPtr
                byteLength = newLen
                currentPages = newPages
                generation &+= 1
            }
            return prev
        }
    }

    private final class TableBox {
        let elementKind: WasmValueKind
        let maxLength: UInt32?
        var elements: [WasmValue]

        init(elementKind: WasmValueKind, initialLength: UInt32, maxLength: UInt32?, initialValue: WasmValue) {
            self.elementKind = elementKind
            self.maxLength = maxLength
            self.elements = Array(repeating: initialValue, count: Int(initialLength))
        }
    }

    private final class GlobalBox {
        var value: WasmValue
        let mutable: Bool

        init(value: WasmValue, mutable: Bool) {
            self.value = value
            self.mutable = mutable
        }
    }

    private var nextId: UInt64 = 1
    private let maxMemoryPages: UInt32
    private var memories: [UInt64: MemBuffer] = [:]

    init(maxMemoryPages: UInt32 = WasmStoreOptions().maxMemoryPages) {
        self.maxMemoryPages = maxMemoryPages
    }
    private var tables: [UInt64: TableBox] = [:]
    private var globals: [UInt64: GlobalBox] = [:]
    private var signatures: [UInt64: WasmFuncSignature] = [:]
    private var funcNames: [UInt64: String] = [:]
    private var hostHandlers: [String: (importId: UInt64, handler: WasmHostCallHandler)] = [:]
    private var defaultMemId: UInt64?
    var lastRequestedMemoryMax: UInt32?
    var lastRequestedTableMax: UInt32?
    var seenExternRefIds: [UInt64] = []
    var disposed = false

    func compileModule(_ bytes: Data) -> Result<any WebAssemblyCompiledModule, WasmEngineError> {
        guard bytes.count >= 8, bytes.starts(with: [0x00, 0x61, 0x73, 0x6d]) else {
            return .failure(WasmEngineError(status: .compile, message: "Invalid Wasm magic header"))
        }
        // Tag-based fake modules: byte[7] selects behavior
        let tag = bytes.count > 8 ? bytes[8] : 0
        switch tag {
        case 1: // i64 + multi-value + memory + host import
            return .success(FakeCompiledModule(
                rawBytes: bytes,
                imports: [
                    WasmImportDescriptor(module: "env", name: "hostFn", kind: "function", params: [.i32], results: [.i32]),
                ],
                exports: [
                    WasmExportDescriptor(name: "memory", kind: "memory", min: 1, max: 4),
                    WasmExportDescriptor(name: "echo64", kind: "function", params: [.i64], results: [.i64]),
                    WasmExportDescriptor(name: "triple", kind: "function", params: [.i32], results: [.i32, .i32, .i32]),
                    WasmExportDescriptor(name: "writeAndGrow", kind: "function", params: [.i32], results: [.i32]),
                    WasmExportDescriptor(name: "callHost", kind: "function", params: [.i32], results: [.i32]),
                    WasmExportDescriptor(name: "trap", kind: "function", params: [], results: []),
                    WasmExportDescriptor(name: "echoExtern", kind: "function", params: [.externRef], results: [.externRef]),
                    WasmExportDescriptor(name: "readMemByte0", kind: "function", params: [], results: [.i32]),
                ],
                customSections: ["producers": [Data("fake-producer".utf8)]]
            ))
        case 2: // requires import that might be missing -> LinkError
            return .success(FakeCompiledModule(
                rawBytes: bytes,
                imports: [
                    WasmImportDescriptor(module: "env", name: "needed", kind: "function", params: [], results: []),
                ],
                exports: []
            ))
        default:
            return .success(FakeCompiledModule(rawBytes: bytes))
        }
    }

    func instantiate(
        module: any WebAssemblyCompiledModule,
        imports: [WasmImportBinding],
        hostCallHandler: WasmHostCallHandler?
    ) -> Result<[WasmInstantiatedExport], WasmEngineError> {
        guard let mod = module as? FakeCompiledModule else {
            return .failure(WasmEngineError(status: .runtime, message: "Wrong module type"))
        }
        for req in mod.imports() {
            guard let binding = imports.first(where: { $0.module == req.module && $0.name == req.name }) else {
                return .failure(WasmEngineError(status: .link, message: "Missing import \(req.module).\(req.name)"))
            }
            if req.kind == "function", let impId = binding.importId, let hostCallHandler {
                hostHandlers["\(req.module).\(req.name)"] = (impId, hostCallHandler)
            }
        }

        var out: [WasmInstantiatedExport] = []
        for exp in mod.exports() {
            let id = nextId
            nextId &+= 1
            switch exp.kind {
            case "memory":
                let mem = MemBuffer(pages: UInt32(exp.min ?? 1), maxPages: exp.max.map(UInt32.init))
                memories[id] = mem
                defaultMemId = id
                out.append(WasmInstantiatedExport(name: exp.name, kind: "memory", id: id))
            case "function":
                let sig = WasmFuncSignature(params: exp.params ?? [], results: exp.results ?? [])
                signatures[id] = sig
                funcNames[id] = exp.name
                out.append(WasmInstantiatedExport(name: exp.name, kind: "function", id: id, params: sig.params, results: sig.results))
            default:
                break
            }
        }
        return .success(out)
    }

    func callFunction(funcId: UInt64, args: [WasmValue], resultCount: Int) -> Result<[WasmValue], WasmEngineError> {
        _ = resultCount
        let name = funcNames[funcId] ?? ""
        switch name {
        case "echo64":
            return .success([args[0]])
        case "triple":
            guard case let .i32(x) = args[0] else { return .failure(WasmEngineError(status: .type, message: "expected i32")) }
            return .success([.i32(x), .i32(x + 1), .i32(x + 2)])
        case "writeAndGrow":
            guard let memId = defaultMemId, let mem = memories[memId], case let .i32(val) = args[0] else {
                return .failure(WasmEngineError(status: .runtime, message: "no memory"))
            }
            // Read byte 0 written by JS, grow by 1 page, write val to byte 65536
            let b0 = mem.bytes[0]
            _ = mem.grow(by: 1)
            mem.bytes[65536] = UInt8(truncatingIfNeeded: val)
            return .success([.i32(Int32(b0))])
        case "callHost":
            guard let host = hostHandlers["env.hostFn"] else {
                return .failure(WasmEngineError(status: .link, message: "missing hostFn"))
            }
            return host.handler(host.importId, args)
        case "trap":
            return .failure(WasmEngineError(status: .runtime, message: "unreachable executed"))
        case "echoExtern":
            if case let .externRef(refId) = args[0] {
                seenExternRefIds.append(refId)
            }
            return .success([args[0]])
        case "readMemByte0":
            guard let memId = defaultMemId, let mem = memories[memId], mem.byteLength > 0 else {
                return .failure(WasmEngineError(status: .runtime, message: "no memory"))
            }
            return .success([.i32(Int32(mem.bytes[0]))])
        default:
            return .success([])
        }
    }

    func functionSignature(funcId: UInt64) -> WasmFuncSignature? {
        signatures[funcId]
    }

    func createMemory(initialPages: UInt32, maxPages: UInt32?, shared: Bool) -> Result<UInt64, WasmEngineError> {
        if shared {
            return .failure(WasmEngineError(status: .type, message: "Shared memory unsupported"))
        }
        if let maxPages, initialPages > maxPages {
            return .failure(WasmEngineError(status: .range, message: "initial > max"))
        }
        lastRequestedMemoryMax = maxPages
        let id = nextId
        nextId &+= 1
        memories[id] = MemBuffer(pages: initialPages, maxPages: maxPages)
        return .success(id)
    }

    func memoryView(memId: UInt64) -> Result<WasmMemoryView, WasmEngineError> {
        guard let mem = memories[memId] else {
            return .failure(WasmEngineError(status: .range, message: "unknown memory"))
        }
        return .success(WasmMemoryView(
            data: mem.byteLength > 0 ? mem.bytes : nil,
            byteLength: mem.byteLength,
            currentPages: mem.currentPages,
            maxPages: mem.maxPages.map { Int32(clamping: $0) } ?? -1,
            generation: mem.generation
        ))
    }

    func growMemory(memId: UInt64, deltaPages: UInt32) -> Result<Int32, WasmEngineError> {
        guard let mem = memories[memId] else {
            return .failure(WasmEngineError(status: .range, message: "unknown memory"))
        }
        let (newPages, overflow) = mem.currentPages.addingReportingOverflow(deltaPages)
        if overflow || newPages > maxMemoryPages {
            return .failure(WasmEngineError(status: .range, message: "Memory grow exceeds store maximum"))
        }
        guard let prev = mem.grow(by: deltaPages) else {
            return .failure(WasmEngineError(status: .range, message: "Memory grow out of bounds"))
        }
        return .success(prev)
    }

    func createTable(elementKind: WasmValueKind, initialLength: UInt32, maxLength: UInt32?, initialValue: WasmValue) -> Result<UInt64, WasmEngineError> {
        lastRequestedTableMax = maxLength
        let id = nextId
        nextId &+= 1
        tables[id] = TableBox(elementKind: elementKind, initialLength: initialLength, maxLength: maxLength, initialValue: initialValue)
        return .success(id)
    }

    func tableSize(tableId: UInt64) -> Result<UInt32, WasmEngineError> {
        guard let t = tables[tableId] else { return .failure(WasmEngineError(status: .range, message: "unknown table")) }
        return .success(UInt32(t.elements.count))
    }

    func tableGet(tableId: UInt64, index: UInt32) -> Result<WasmValue, WasmEngineError> {
        guard let t = tables[tableId], Int(index) < t.elements.count else {
            return .failure(WasmEngineError(status: .range, message: "table get out of bounds"))
        }
        return .success(t.elements[Int(index)])
    }

    func tableSet(tableId: UInt64, index: UInt32, value: WasmValue) -> Result<Void, WasmEngineError> {
        guard let t = tables[tableId], Int(index) < t.elements.count else {
            return .failure(WasmEngineError(status: .range, message: "table set out of bounds"))
        }
        t.elements[Int(index)] = value
        return .success(())
    }

    func tableGrow(tableId: UInt64, delta: UInt32, initialValue: WasmValue) -> Result<Int32, WasmEngineError> {
        guard let t = tables[tableId] else { return .failure(WasmEngineError(status: .range, message: "unknown table")) }
        let prev = Int32(t.elements.count)
        let newCount = t.elements.count + Int(delta)
        if let maxLen = t.maxLength, newCount > Int(maxLen) {
            return .failure(WasmEngineError(status: .range, message: "table grow out of bounds"))
        }
        t.elements.append(contentsOf: Array(repeating: initialValue, count: Int(delta)))
        return .success(prev)
    }

    func createGlobal(initialValue: WasmValue, mutable: Bool) -> Result<UInt64, WasmEngineError> {
        let id = nextId
        nextId &+= 1
        globals[id] = GlobalBox(value: initialValue, mutable: mutable)
        return .success(id)
    }

    func globalGet(globalId: UInt64) -> Result<WasmValue, WasmEngineError> {
        guard let g = globals[globalId] else { return .failure(WasmEngineError(status: .range, message: "unknown global")) }
        return .success(g.value)
    }

    func globalSet(globalId: UInt64, value: WasmValue) -> Result<Void, WasmEngineError> {
        guard let g = globals[globalId] else { return .failure(WasmEngineError(status: .range, message: "unknown global")) }
        guard g.mutable else { return .failure(WasmEngineError(status: .type, message: "immutable global")) }
        g.value = value
        return .success(())
    }

    func drainDroppedExternRefs() -> [UInt64] { [] }

    func dispose() {
        disposed = true
        memories.removeAll()
        tables.removeAll()
        globals.removeAll()
    }
}

private final class FakeWebAssemblyEngine: WebAssemblyEngineProviding, @unchecked Sendable {
    var createdSessions: [FakeWasmStoreSession] = []

    var isAvailable: Bool { true }

    func validate(_ bytes: Data) -> Result<Void, WasmEngineError> {
        guard bytes.count >= 8, bytes.starts(with: [0x00, 0x61, 0x73, 0x6d]) else {
            return .failure(WasmEngineError(status: .compile, message: "Invalid Wasm"))
        }
        return .success(())
    }

    func makeStoreSession(options: WasmStoreOptions) -> Result<any WebAssemblyStoreSession, WasmEngineError> {
        let s = FakeWasmStoreSession(maxMemoryPages: options.maxMemoryPages)
        createdSessions.append(s)
        return .success(s)
    }
}

// MARK: - M21 Tests

@Suite("M21 WebAssembly Bridge & Strict JSC Tests", .serialized, .jsRuntimeGate)
struct M21WebAssemblyTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m21-wasm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("NoOpWebAssemblyEngine + VIBEARBOR_IOS_STRICT_JSC=1 leaves globalThis.WebAssembly undefined")
    func strictJSCWithNoOpEngineLeavesWebAssemblyUndefined() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let prevStrict = ProcessInfo.processInfo.environment["VIBEARBOR_IOS_STRICT_JSC"]
        setenv("VIBEARBOR_IOS_STRICT_JSC", "1", 1)
        defer {
            if let prevStrict {
                setenv("VIBEARBOR_IOS_STRICT_JSC", prevStrict, 1)
            } else {
                unsetenv("VIBEARBOR_IOS_STRICT_JSC")
            }
        }

        let sandbox = SandboxPolicy(sandboxRoot: dir.path)
        let session = try #require(JSSession(
            cwd: dir.path,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            wasmEngine: NoOpWebAssemblyEngine()
        ))
        defer { session.closeAll() }

        let typeofWasm = session.evaluateScript("typeof globalThis.WebAssembly")?.toString()
        #expect(typeofWasm == "undefined")
    }

    @Test("WebAssemblyBridge supports errors, i64 BigInt, multi-value, externref null vs undefined, streaming MIME, Option B memory sync/detach, and exact JS exception propagation")
    func webAssemblyBridgeFullSemantics() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let prevStrict = ProcessInfo.processInfo.environment["VIBEARBOR_IOS_STRICT_JSC"]
        setenv("VIBEARBOR_IOS_STRICT_JSC", "1", 1)
        defer {
            if let prevStrict {
                setenv("VIBEARBOR_IOS_STRICT_JSC", prevStrict, 1)
            } else {
                unsetenv("VIBEARBOR_IOS_STRICT_JSC")
            }
        }

        let fakeEngine = FakeWebAssemblyEngine()
        let sandbox = SandboxPolicy(sandboxRoot: dir.path)
        let session = try #require(JSSession(
            cwd: dir.path,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            wasmEngine: fakeEngine
        ))

        let script = #"""
        (async function() {
            const results = {};

            // 1. Symbol.toStringTag & Error subclasses
            results.tag = WebAssembly[Symbol.toStringTag];
            const ce = new WebAssembly.CompileError("bad");
            const le = new WebAssembly.LinkError("link");
            const re = new WebAssembly.RuntimeError("trap");
            results.errorsOk = (ce instanceof Error) && (ce instanceof WebAssembly.CompileError) && ce.name === "CompileError"
                && (le instanceof Error) && le.name === "LinkError"
                && (re instanceof Error) && re.name === "RuntimeError";

            // 2. validate
            results.validTrue = WebAssembly.validate(new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]));
            results.validFalse = WebAssembly.validate(new Uint8Array([1, 2, 3, 4]));

            // 3. CompileError on invalid bytes
            let compileErrName = null;
            try { new WebAssembly.Module(new Uint8Array([1, 2, 3])); } catch (e) { compileErrName = e.name; }
            results.compileErrName = compileErrName;

            // 4. LinkError on missing import
            const modNeed = new WebAssembly.Module(new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 2]));
            let linkErrName = null;
            try { new WebAssembly.Instance(modNeed, { env: {} }); } catch (e) { linkErrName = e.name; }
            results.linkErrName = linkErrName;

            // 5. Module.exports, imports, customSections
            const wasmTag1 = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 1]);
            const mod = new WebAssembly.Module(wasmTag1);
            results.modImports = WebAssembly.Module.imports(mod).map(i => `${i.module}.${i.name}:${i.kind}`).join(",");
            results.modExportsLen = WebAssembly.Module.exports(mod).length;
            const secs = WebAssembly.Module.customSections(mod, "producers");
            results.customSectionText = secs.length === 1 && (secs[0] instanceof ArrayBuffer)
                ? new TextDecoder().decode(new Uint8Array(secs[0]))
                : "";

            // 6. Instantiate + exact JS exception identity propagation
            const sentinelErr = { customCode: "E_SENTINEL", message: "boom" };
            const inst = new WebAssembly.Instance(mod, {
                env: {
                    hostFn: (x) => {
                        if (x < 0) throw sentinelErr;
                        return x * 2;
                    }
                }
            });
            results.exportsFrozen = Object.isFrozen(inst.exports);
            results.hostOk = inst.exports.callHost(21);

            let caught = null;
            try { inst.exports.callHost(-1); } catch (e) { caught = e; }
            results.exactExceptionIdentity = (caught === sentinelErr);

            // RuntimeError trap
            let trapErrName = null;
            try { inst.exports.trap(); } catch (e) { trapErrName = e.name; }
            results.trapErrName = trapErrName;

            // 7. i64 BigInt round-trip & TypeError on Number
            const big1 = 9007199254740993n;
            const bigNeg = -1234567890123456789n;
            results.i64PosOk = inst.exports.echo64(big1) === big1;
            results.i64NegOk = inst.exports.echo64(bigNeg) === bigNeg;
            let i64TypeErr = false;
            try { inst.exports.echo64(42); } catch (e) { i64TypeErr = (e instanceof TypeError); }
            results.i64TypeErr = i64TypeErr;

            // 8. Multi-value Array unboxing
            const tri = inst.exports.triple(10);
            results.multiValueOk = Array.isArray(tri) && tri.length === 3 && tri[0] === 10 && tri[1] === 11 && tri[2] === 12;

            // 9. null vs undefined externref in Table, Global, and Func
            const extTable = new WebAssembly.Table({ element: "externref", initial: 2 });
            results.tableDefaultIsUndefined = (extTable.get(0) === undefined);
            extTable.set(1, null);
            results.tableSetNullIsNull = (extTable.get(1) === null);
            const obj = { k: 1 };
            extTable.set(0, obj);
            results.tableObjIdentity = (extTable.get(0) === obj);
            results.externUndefinedRoundtrip = (inst.exports.echoExtern(undefined) === undefined);
            results.externNullRoundtrip = (inst.exports.echoExtern(null) === null);

            const g64 = new WebAssembly.Global({ value: "i64", mutable: true }, -42n);
            results.global64Init = (g64.value === -42n && g64.valueOf() === -42n);
            g64.value = 123n;
            results.global64Updated = (g64.value === 123n);

            // 10. Option B memory.buffer sync + transfer(0) detach on grow
            const mem = inst.exports.memory;
            const buf1 = mem.buffer;
            new Uint8Array(buf1)[0] = 0x55;
            const readBackFromWasm = inst.exports.writeAndGrow(0x77);
            results.jsToWasmSyncOk = (readBackFromWasm === 0x55);
            results.buf1DetachedAfterInternalGrow = (buf1.byteLength === 0 && buf1.detached === true);
            const buf2 = mem.buffer;
            results.buf2Different = (buf2 !== buf1 && buf2.byteLength === 131072);
            results.wasmToJsSyncOk = (new Uint8Array(buf2)[65536] === 0x77);

            // grow(0) must NOT detach
            const prevPages0 = mem.grow(0);
            results.growZeroNoDetach = (prevPages0 === 2 && !buf2.detached && mem.buffer === buf2);

            // grow(1) MUST detach
            const prevPages1 = mem.grow(1);
            results.growOneDetached = (prevPages1 === 2 && buf2.detached === true && mem.buffer.byteLength === 196608);

            // 11. compileStreaming / instantiateStreaming MIME validation
            const goodResp = new Response(wasmTag1, { status: 200, headers: { "content-type": "application/wasm; charset=utf-8" } });
            const badMimeResp = new Response(wasmTag1, { status: 200, headers: { "content-type": "text/plain" } });
            const notOkResp = new Response(wasmTag1, { status: 404, headers: { "content-type": "application/wasm" } });

            const streamed = await WebAssembly.instantiateStreaming(goodResp, { env: { hostFn: (x) => x + 1 } });
            results.streamingOk = (streamed.instance.exports.callHost(9) === 10);

            let mimeRejected = false;
            try { await WebAssembly.compileStreaming(badMimeResp); } catch (e) { mimeRejected = (e instanceof TypeError); }
            results.mimeRejected = mimeRejected;

            let notOkRejected = false;
            try { await WebAssembly.instantiateStreaming(notOkResp); } catch (e) { notOkRejected = (e instanceof TypeError); }
            results.notOkRejected = notOkRejected;

            globalThis.__m21BufKeepAlive = mem.buffer;
            globalThis.__m21Results = results;
        })();
        """#

        _ = session.evaluateScript(script)
        _ = session.drainUntilIdle(timeout: 5.0)
        #expect(session.lastError == nil, "JS error: \(session.lastError ?? "")")

        let res = session.eventLoop.performSync { () -> [String: Any]? in
            session.context?.objectForKeyedSubscript("__m21Results")?.toDictionary() as? [String: Any]
        } ?? nil

        let dict = try #require(res)
        #expect(dict["tag"] as? String == "WebAssembly")
        #expect(dict["errorsOk"] as? Bool == true)
        #expect(dict["validTrue"] as? Bool == true)
        #expect(dict["validFalse"] as? Bool == false)
        #expect(dict["compileErrName"] as? String == "CompileError")
        #expect(dict["linkErrName"] as? String == "LinkError")
        #expect(dict["modImports"] as? String == "env.hostFn:function")
        #expect(dict["modExportsLen"] as? Int == 8)
        #expect(dict["customSectionText"] as? String == "fake-producer")
        #expect(dict["exportsFrozen"] as? Bool == true)
        #expect(dict["hostOk"] as? Int == 42)
        #expect(dict["exactExceptionIdentity"] as? Bool == true)
        #expect(dict["trapErrName"] as? String == "RuntimeError")
        #expect(dict["i64PosOk"] as? Bool == true)
        #expect(dict["i64NegOk"] as? Bool == true)
        #expect(dict["i64TypeErr"] as? Bool == true)
        #expect(dict["multiValueOk"] as? Bool == true)
        #expect(dict["tableDefaultIsUndefined"] as? Bool == true)
        #expect(dict["tableSetNullIsNull"] as? Bool == true)
        #expect(dict["tableObjIdentity"] as? Bool == true)
        #expect(dict["externUndefinedRoundtrip"] as? Bool == true)
        #expect(dict["externNullRoundtrip"] as? Bool == true)
        #expect(dict["global64Init"] as? Bool == true)
        #expect(dict["global64Updated"] as? Bool == true)
        #expect(dict["jsToWasmSyncOk"] as? Bool == true)
        #expect(dict["buf1DetachedAfterInternalGrow"] as? Bool == true)
        #expect(dict["buf2Different"] as? Bool == true)
        #expect(dict["wasmToJsSyncOk"] as? Bool == true)
        #expect(dict["growZeroNoDetach"] as? Bool == true)
        #expect(dict["growOneDetached"] as? Bool == true)
        #expect(dict["streamingOk"] as? Bool == true)
        #expect(dict["mimeRejected"] as? Bool == true)
        #expect(dict["notOkRejected"] as? Bool == true)

        // Check closeAll() detaches live ArrayBuffer BEFORE disposing the store!
        let bufBeforeCloseDetached = session.eventLoop.performSync {
            session.context?.objectForKeyedSubscript("__m21BufKeepAlive")?.objectForKeyedSubscript("detached")?.toBool()
        } ?? true
        #expect(bufBeforeCloseDetached == false)

        let keptBuf = session.eventLoop.performSync {
            session.context?.objectForKeyedSubscript("__m21BufKeepAlive")
        } ?? nil

        session.closeAll()
        #expect(fakeEngine.createdSessions.first?.disposed == true)
        #expect(keptBuf?.objectForKeyedSubscript("detached")?.toBool() == true)
    }

    @Test("WebAssemblyBridge hardening: spoofed detached/transfer, throwing host writes, externref reuse, large max, hidden helpers")
    func webAssemblyBridgeHardeningChecks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeEngine = FakeWebAssemblyEngine()
        let sandbox = SandboxPolicy(sandboxRoot: dir.path)
        let session = try #require(JSSession(
            cwd: dir.path,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            wasmEngine: fakeEngine
        ))
        defer { session.closeAll() }

        let script = #"""
        (function() {
            const out = {};

            // 1. No internal __vaWasm* helpers leaked on globalThis
            out.noGlobalDetach = (globalThis.__vaWasmDetachBuffer === undefined);
            out.noGlobalInvoke = (globalThis.__vaWasmInvokeHostFn === undefined);
            out.noGlobalValidate = (globalThis.__vaWasmValidate === undefined);
            out.noGlobalCompile = (globalThis.__vaWasmCompile === undefined);

            // 2. Large Memory/Table maxima >= 2^31 passed accurately as UInt32 (never negative)
            new WebAssembly.Memory({ initial: 0, maximum: 2_147_483_648 });
            new WebAssembly.Table({ element: "externref", initial: 0, maximum: 2_147_483_648 });
            out.largeMaxConstructed = true;

            // 3. Host import writes to memory.buffer then throws -> writes preserved in WASM memory
            const wasmTag1 = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 1]);
            const mod = new WebAssembly.Module(wasmTag1);
            let instRef = null;
            const hostErr = new Error("host boom after write");
            instRef = new WebAssembly.Instance(mod, {
                env: {
                    hostFn: () => {
                        new Uint8Array(instRef.exports.memory.buffer)[0] = 0xab;
                        throw hostErr;
                    }
                }
            });
            let caught = null;
            try { instRef.exports.callHost(1); } catch (e) { caught = e; }
            out.hostErrPreserved = (caught === hostErr);
            out.writePreservedInWasm = (instRef.exports.readMemByte0() === 0xab);
            out.writePreservedInBuffer = (new Uint8Array(instRef.exports.memory.buffer)[0] === 0xab);

            // 4. Spoofed `buf.detached = false` & spoofed `buf.transfer` after real transfer(0)
            const buf = instRef.exports.memory.buffer;
            buf.transfer(0);
            Object.defineProperty(buf, "detached", { value: false, configurable: true });
            Object.defineProperty(buf, "transfer", { value: () => {}, configurable: true });
            // Subsequent WASM call must safely detect detached C buffer (no UAF) and allocate fresh buffer
            const afterDetached = instRef.exports.readMemByte0();
            const freshBuf = instRef.exports.memory.buffer;
            out.freshAfterSpoofedDetach = (afterDetached === 0xab && freshBuf !== buf && freshBuf.byteLength === 65536);

            // Spoofed `buf.transfer` must not stop internal memory.grow from detaching freshBuf
            Object.defineProperty(freshBuf, "transfer", { value: () => {}, configurable: true });
            Object.defineProperty(freshBuf, "detached", { value: false, configurable: true });
            instRef.exports.writeAndGrow(0x33);
            const realDetachedAfterGrow = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "detached").get.call(freshBuf);
            out.nativeTransferDetachedDespiteSpoof = (realDetachedAfterGrow === true && instRef.exports.memory.buffer.byteLength === 131072);

            // 5. Repeated undefined & repeated object externref reuse sentinel/existing ID
            out.undef1 = instRef.exports.echoExtern(undefined) === undefined;
            out.undef2 = instRef.exports.echoExtern(undefined) === undefined;
            out.undef3 = instRef.exports.echoExtern(undefined) === undefined;
            const sharedObj = { id: 42 };
            out.obj1 = instRef.exports.echoExtern(sharedObj) === sharedObj;
            out.obj2 = instRef.exports.echoExtern(sharedObj) === sharedObj;

            globalThis.__m21HardeningOut = out;
        })();
        """#

        _ = session.evaluateScript(script)
        #expect(session.lastError == nil, "JS error: \(session.lastError ?? "")")

        let dict = try #require(session.eventLoop.performSync {
            session.context?.objectForKeyedSubscript("__m21HardeningOut")?.toDictionary() as? [String: Any]
        } ?? nil)

        #expect(dict["noGlobalDetach"] as? Bool == true)
        #expect(dict["noGlobalInvoke"] as? Bool == true)
        #expect(dict["noGlobalValidate"] as? Bool == true)
        #expect(dict["noGlobalCompile"] as? Bool == true)
        #expect(dict["largeMaxConstructed"] as? Bool == true)
        #expect(dict["hostErrPreserved"] as? Bool == true)
        #expect(dict["writePreservedInWasm"] as? Bool == true)
        #expect(dict["writePreservedInBuffer"] as? Bool == true)
        #expect(dict["freshAfterSpoofedDetach"] as? Bool == true)
        #expect(dict["nativeTransferDetachedDespiteSpoof"] as? Bool == true)
        #expect(dict["undef1"] as? Bool == true)
        #expect(dict["undef2"] as? Bool == true)
        #expect(dict["undef3"] as? Bool == true)
        #expect(dict["obj1"] as? Bool == true)
        #expect(dict["obj2"] as? Bool == true)

        let store = try #require(fakeEngine.createdSessions.first)
        #expect(store.lastRequestedMemoryMax == 2_147_483_648)
        #expect(store.lastRequestedTableMax == 2_147_483_648)
        // First 3 undefined externrefs all hit sentinel 1; 2 object externrefs share the same ID >= 2.
        #expect(store.seenExternRefIds.count == 5)
        #expect(store.seenExternRefIds[0] == 1)
        #expect(store.seenExternRefIds[1] == 1)
        #expect(store.seenExternRefIds[2] == 1)
        #expect(store.seenExternRefIds[3] >= 2)
        #expect(store.seenExternRefIds[4] == store.seenExternRefIds[3])
    }

    @Test("Zero-copy WebAssembly.Memory.buffer: direct visibility, identity stability, pin-free views, transfer copy isolation, 0-page, and failing grow")
    func zeroCopyMemoryBufferSemantics() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeEngine = FakeWebAssemblyEngine()
        let sandbox = SandboxPolicy(sandboxRoot: dir.path)
        let session = try #require(JSSession(
            cwd: dir.path,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            wasmEngine: fakeEngine
        ))

        let script = #"""
        (function() {
            const out = {};

            // 1. Zero-copy visibility without host calls + identity stability across no-grow calls
            const wasmTag1 = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 1]);
            const mod = new WebAssembly.Module(wasmTag1);
            const inst = new WebAssembly.Instance(mod, { env: { hostFn: (x) => x } });
            const mem = inst.exports.memory;
            const buf0 = mem.buffer;
            new Uint8Array(buf0)[0] = 0x42;
            out.zeroCopyRead = (inst.exports.readMemByte0() === 0x42);
            out.identityStable = (mem.buffer === buf0 && inst.exports.echo64(7n) === 7n && mem.buffer === buf0);

            // 2. Pin-free TextDecoder.decode, WebAssembly.Module, and crypto.getRandomValues on subview, then grow(1) detaches
            const sub16 = new Uint8Array(buf0, 0, 16);
            sub16.set([0x68, 0x65, 0x6c, 0x6c, 0x6f]); // "hello"
            const decoded = new TextDecoder().decode(new Uint8Array(buf0, 0, 5));
            out.textDecoderOk = (decoded === "hello");

            crypto.getRandomValues(sub16);
            out.randomValuesCalled = true;

            // Place a valid 8-byte wasm header into [0..8) and construct WebAssembly.Module over it
            sub16.set([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00], 0);
            const modFromWasmBuf = new WebAssembly.Module(new Uint8Array(buf0, 0, 8));
            out.moduleFromWasmViewOk = (modFromWasmBuf instanceof WebAssembly.Module);

            // grow(1) MUST detach buf0 (no JSC pinning!)
            mem.grow(1);
            out.detachedAfterPinFreeAPIs = (buf0.detached === true && buf0.byteLength === 0);

            // 3. Same-length transfer(), transfer(byteLength), and transferToFixedLength()
            const b1 = mem.buffer;
            const expectedLen = b1.byteLength;
            const b1View = new Uint8Array(b1);
            b1View[0] = 0x11;
            let valueOfCalls = 0;
            const lenObj = { valueOf() { valueOfCalls += 1; return expectedLen; } };
            const copy1 = b1.transfer(lenObj);
            out.valueOfEvaluatedOnce = (valueOfCalls === 1);
            out.b1Detached = (b1.detached === true && b1.byteLength === 0);
            out.copy1NotDetached = (copy1.detached === false && copy1.byteLength === expectedLen);
            out.copy1PreservedByte = (new Uint8Array(copy1)[0] === 0x11);

            // Mutating copy1 must NOT affect WASM linear memory
            new Uint8Array(copy1)[0] = 0xAA;
            out.copy1NonAliasing = (inst.exports.readMemByte0() === 0x11);

            // transfer() with no args
            const b2 = mem.buffer;
            new Uint8Array(b2)[0] = 0x22;
            const copy2 = b2.transfer();
            out.b2Detached = (b2.detached === true);
            new Uint8Array(copy2)[0] = 0xBB;
            out.copy2NonAliasing = (inst.exports.readMemByte0() === 0x22);

            // transferToFixedLength()
            const b3 = mem.buffer;
            new Uint8Array(b3)[0] = 0x33;
            const copy3 = b3.transferToFixedLength();
            out.b3Detached = (b3.detached === true);
            new Uint8Array(copy3)[0] = 0xCC;
            out.copy3NonAliasing = (inst.exports.readMemByte0() === 0x33);

            // 4. 0-page initial memory
            const mem0 = new WebAssembly.Memory({ initial: 0, maximum: 2 });
            const zBuf = mem0.buffer;
            out.zeroPageInit = (zBuf.byteLength === 0 && zBuf.detached === false);
            out.zeroPageDecode = (new TextDecoder().decode(new Uint8Array(zBuf)) === "");
            crypto.getRandomValues(new Uint8Array(zBuf));
            mem0.grow(1);
            out.zeroPageDetachedOnGrow = (zBuf.detached === true && zBuf.byteLength === 0 && mem0.buffer.byteLength === 65536);

            // 5. Failing mem.grow(tooMany) throwing RangeError does NOT detach existing mem.buffer
            const memMax = new WebAssembly.Memory({ initial: 1, maximum: 2 });
            const liveBuf = memMax.buffer;
            let growThrewRange = false;
            try { memMax.grow(2); } catch (e) { growThrewRange = (e instanceof RangeError); }
            out.growTooManyRangeErr = growThrewRange;
            out.liveBufNotDetachedOnFail = (liveBuf.detached === false && liveBuf.byteLength === 65536 && memMax.buffer === liveBuf);

            // Unbounded memory exceeding store maxMemoryPages (4096) also preserves buffer
            const memUnbounded = new WebAssembly.Memory({ initial: 1 });
            const unboundedBuf = memUnbounded.buffer;
            let storeMaxThrewRange = false;
            try { memUnbounded.grow(5000); } catch (e) { storeMaxThrewRange = (e instanceof RangeError); }
            out.storeMaxRangeErr = storeMaxThrewRange;
            out.unboundedNotDetachedOnFail = (unboundedBuf.detached === false && unboundedBuf.byteLength === 65536 && memUnbounded.buffer === unboundedBuf);

            globalThis.__m21CopyKeepAlive = copy1;
            globalThis.__m21ZeroCopyOut = out;
        })();
        """#

        _ = session.evaluateScript(script)
        #expect(session.lastError == nil, "JS error: \(session.lastError ?? "")")

        let dict = try #require(session.eventLoop.performSync {
            session.context?.objectForKeyedSubscript("__m21ZeroCopyOut")?.toDictionary() as? [String: Any]
        } ?? nil)

        #expect(dict["zeroCopyRead"] as? Bool == true)
        #expect(dict["identityStable"] as? Bool == true)
        #expect(dict["textDecoderOk"] as? Bool == true)
        #expect(dict["randomValuesCalled"] as? Bool == true)
        #expect(dict["moduleFromWasmViewOk"] as? Bool == true)
        #expect(dict["detachedAfterPinFreeAPIs"] as? Bool == true)
        #expect(dict["valueOfEvaluatedOnce"] as? Bool == true)
        #expect(dict["b1Detached"] as? Bool == true)
        #expect(dict["copy1NotDetached"] as? Bool == true)
        #expect(dict["copy1PreservedByte"] as? Bool == true)
        #expect(dict["copy1NonAliasing"] as? Bool == true)
        #expect(dict["b2Detached"] as? Bool == true)
        #expect(dict["copy2NonAliasing"] as? Bool == true)
        #expect(dict["b3Detached"] as? Bool == true)
        #expect(dict["copy3NonAliasing"] as? Bool == true)
        #expect(dict["zeroPageInit"] as? Bool == true)
        #expect(dict["zeroPageDecode"] as? Bool == true)
        #expect(dict["zeroPageDetachedOnGrow"] as? Bool == true)
        #expect(dict["growTooManyRangeErr"] as? Bool == true)
        #expect(dict["liveBufNotDetachedOnFail"] as? Bool == true)
        #expect(dict["storeMaxRangeErr"] as? Bool == true)
        #expect(dict["unboundedNotDetachedOnFail"] as? Bool == true)

        let keptCopy = session.eventLoop.performSync {
            session.context?.objectForKeyedSubscript("__m21CopyKeepAlive")
        } ?? nil

        // Transfer copy must survive session.closeAll() without detaching or corrupting data
        session.closeAll()
        let copyDetachedAfterClose = keptCopy?.objectForKeyedSubscript("detached")?.toBool()
        let copyByteAfterClose = keptCopy?.context?.evaluateScript("(function(ab){ return new Uint8Array(ab)[0]; })")?.call(withArguments: [keptCopy as Any])?.toInt32()
        #expect(copyDetachedAfterClose == false)
        #expect(copyByteAfterClose == 0xAA)
    }

    @Test("VIBEARBOR_TRACE_REJECTIONS=1 logs unhandled WebAssembly.instantiate(...).then(...) rejections to stderr without changing exitCode, and stays silent when unset")
    func optInTraceRejectionsDiagnostics() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sandbox = SandboxPolicy(sandboxRoot: dir.path)
        let fakeEngine = FakeWebAssemblyEngine()

        // 1. Enabled: unawaited WebAssembly.instantiate(...).then(...) logs to stderr without changing exitCode or lastError
        let tracedSession = try #require(JSSession(
            cwd: dir.path,
            env: ["VIBEARBOR_TRACE_REJECTIONS": "1"],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            wasmEngine: fakeEngine
        ))
        defer { tracedSession.closeAll() }

        _ = tracedSession.evaluateScript("""
        WebAssembly.instantiate(new Uint8Array([1, 2, 3])).then(function() {});
        WebAssembly.instantiate(new Uint8Array([1, 2, 3])).then(function() {}).catch(function() {});
        """)
        _ = tracedSession.drainUntilIdle(timeout: 2.0)

        let tracedOut = tracedSession.snapshotOutput()
        #expect(tracedOut.stderr.contains("UnhandledPromiseRejection:"))
        #expect(tracedSession.exitCode == nil)
        #expect(tracedSession.lastError == nil)
        let rejectionLines = tracedOut.stderr.split(separator: "\n").filter { $0.contains("UnhandledPromiseRejection:") }
        #expect(rejectionLines.count == 1)

        // 2. Unset: silent
        let silentSession = try #require(JSSession(
            cwd: dir.path,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            wasmEngine: fakeEngine
        ))
        defer { silentSession.closeAll() }

        _ = silentSession.evaluateScript("""
        WebAssembly.instantiate(new Uint8Array([1, 2, 3])).then(function() {});
        """)
        _ = silentSession.drainUntilIdle(timeout: 2.0)

        let silentOut = silentSession.snapshotOutput()
        #expect(silentOut.stderr.isEmpty)
        #expect(silentSession.exitCode == nil)
        #expect(silentSession.lastError == nil)
    }
}
