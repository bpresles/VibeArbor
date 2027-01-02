import Darwin
import Foundation
import JavaScriptCore

/// Per-`JSSession` WebAssembly runtime bridge installing `globalThis.WebAssembly`
/// onto `JSContext` with zero-copy `ArrayBuffer` memory views,
/// exact `BigInt` `i64` transport, `externref`/`funcref` identity tables, and
/// exact JS exception tunneling across host imports.
final class WebAssemblyBridge: @unchecked Sendable {
    enum WasmBufferResolution {
        case notWasmBuffer
        case detachedOrStale
        case live(pointer: UnsafeMutableRawPointer?, byteLength: Int)
    }

    private final class WasmMemoryBox {
        let memId: UInt64
        var jsBuffer: JSValue?
        var jsWrapper: JSValue?
        var lastGeneration: UInt64 = 0
        var lastByteLength: Int = 0

        init(memId: UInt64) {
            self.memId = memId
        }
    }

    private unowned let session: JSSession
    private weak var context: JSContext?
    private let engine: any WebAssemblyEngineProviding
    private let storeOptions = WasmStoreOptions()
    private var storeSession: (any WebAssemblyStoreSession)?

    private var nextModuleId: UInt64 = 1
    private var modules: [UInt64: any WebAssemblyCompiledModule] = [:]

    private var nextHostImportId: UInt64 = 1
    private var hostImportCallbacks: [UInt64: JSValue] = [:]

    private var funcCache: [UInt64: JSValue] = [:]
    private var memoryMap: [UInt64: WasmMemoryBox] = [:]
    private var tableMap: [UInt64: JSValue] = [:]
    private var globalMap: [UInt64: JSValue] = [:]

    private var nextExternRefId: UInt64 = 2
    private var externRefTable: [UInt64: JSValue] = [:]
    private var pendingJSExceptions: [JSValue] = []

    // Private JS helper closures returned by the shim IIFE (never published on globalThis).
    private var jsMakeError: JSValue?
    private var jsMakeBigInt64: JSValue?
    private var jsInvokeHostFn: JSValue?
    private var jsDetachBuffer: JSValue?
    private var jsIsBufferDetached: JSValue?
    private var jsToBytes: JSValue?
    private var jsEncodeJSVal: JSValue?
    private var jsUnpackMultiResult: JSValue?
    private var jsWrapExportedFunc: JSValue?
    private var jsMakeMemoryFromId: JSValue?
    private var jsMakeTableFromId: JSValue?
    private var jsMakeGlobalFromId: JSValue?
    private var jsRegisterWasmBuffer: JSValue?
    private var jsMakeEmptyBuffer: JSValue?

    private var activeCallDepth: Int = 0
    private var disposed: Bool = false

    init(session: JSSession, engine: any WebAssemblyEngineProviding) {
        self.session = session
        self.engine = engine
    }

    func install(on context: JSContext) {
        self.context = context
        let nativeHooks = makeNativeHooksObject(on: context)
        guard let initFn = context.evaluateScript(Self.shimJS),
              let helpers = initFn.call(withArguments: [context.globalObject as Any, nativeHooks])
        else {
            return
        }
        jsMakeError = helpers.objectForKeyedSubscript("makeError")
        jsMakeBigInt64 = helpers.objectForKeyedSubscript("makeBigInt64")
        jsInvokeHostFn = helpers.objectForKeyedSubscript("invokeHostFn")
        jsDetachBuffer = helpers.objectForKeyedSubscript("detachBuffer")
        jsIsBufferDetached = helpers.objectForKeyedSubscript("isBufferDetached")
        jsToBytes = helpers.objectForKeyedSubscript("toBytes")
        jsEncodeJSVal = helpers.objectForKeyedSubscript("encodeJSVal")
        jsUnpackMultiResult = helpers.objectForKeyedSubscript("unpackMultiResult")
        jsWrapExportedFunc = helpers.objectForKeyedSubscript("wrapExportedFunc")
        jsMakeMemoryFromId = helpers.objectForKeyedSubscript("makeMemoryFromId")
        jsMakeTableFromId = helpers.objectForKeyedSubscript("makeTableFromId")
        jsMakeGlobalFromId = helpers.objectForKeyedSubscript("makeGlobalFromId")
        jsRegisterWasmBuffer = helpers.objectForKeyedSubscript("registerWasmBuffer")
        jsMakeEmptyBuffer = helpers.objectForKeyedSubscript("makeEmptyBuffer")
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true

        if let ctx = context {
            for box in memoryMap.values {
                detachBufferIfNeeded(box.jsBuffer, in: ctx)
                box.jsBuffer = nil
                box.jsWrapper = nil
            }
        }
        memoryMap.removeAll()
        tableMap.removeAll()
        globalMap.removeAll()
        funcCache.removeAll()
        hostImportCallbacks.removeAll()
        modules.removeAll()
        externRefTable.removeAll()
        pendingJSExceptions.removeAll()

        jsMakeError = nil
        jsMakeBigInt64 = nil
        jsInvokeHostFn = nil
        jsDetachBuffer = nil
        jsIsBufferDetached = nil
        jsToBytes = nil
        jsEncodeJSVal = nil
        jsUnpackMultiResult = nil
        jsWrapExportedFunc = nil
        jsMakeMemoryFromId = nil
        jsMakeTableFromId = nil
        jsMakeGlobalFromId = nil
        jsRegisterWasmBuffer = nil
        jsMakeEmptyBuffer = nil

        storeSession?.dispose()
        storeSession = nil
        context = nil
    }

    // MARK: - Store & Hook Installation

    private func ensureStoreSession() -> Result<any WebAssemblyStoreSession, WasmEngineError> {
        if disposed {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly session is disposed"))
        }
        if let existing = storeSession {
            return .success(existing)
        }
        switch engine.makeStoreSession(options: storeOptions) {
        case let .success(created):
            storeSession = created
            return .success(created)
        case let .failure(err):
            return .failure(err)
        }
    }

    private func makeNativeHooksObject(on ctx: JSContext) -> JSValue {
        let validateFn: @convention(block) (JSValue) -> Bool = { [weak self] bytesVal in
            guard let self, let ctx = self.context else { return false }
            guard let data = self.extractBufferSource(from: bytesVal, in: ctx) else {
                self.throwError(WasmEngineError(status: .type, message: "WebAssembly.validate requires a BufferSource"), in: ctx)
                return false
            }
            if !self.engine.isAvailable {
                return false
            }
            if case .success = self.engine.validate(data) {
                return true
            }
            return false
        }

        let compileFn: @convention(block) (JSValue) -> UInt64 = { [weak self] bytesVal in
            guard let self, let ctx = self.context else { return 0 }
            guard let data = self.extractBufferSource(from: bytesVal, in: ctx) else {
                self.throwError(WasmEngineError(status: .type, message: "WebAssembly.Module requires a BufferSource"), in: ctx)
                return 0
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
            switch store.compileModule(data) {
            case let .success(mod):
                let id = self.nextModuleId
                self.nextModuleId &+= 1
                self.modules[id] = mod
                return id
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
        }

        let moduleImportsFn: @convention(block) (UInt64) -> JSValue = { [weak self] modId in
            guard let self, let ctx = self.context else { return JSValue() }
            guard let mod = self.modules[modId] else {
                return JSValue(newArrayIn: ctx)
            }
            let imports = mod.imports()
            guard let arr = JSValue(newArrayIn: ctx) else { return JSValue(undefinedIn: ctx) }
            for (idx, imp) in imports.enumerated() {
                let obj = JSValue(newObjectIn: ctx)
                obj?.setObject(imp.module, forKeyedSubscript: "module" as NSString)
                obj?.setObject(imp.name, forKeyedSubscript: "name" as NSString)
                obj?.setObject(imp.kind, forKeyedSubscript: "kind" as NSString)
                if let valType = imp.valType {
                    obj?.setObject(valType.jsTypeName, forKeyedSubscript: "__valType" as NSString)
                }
                arr.setValue(obj, at: idx)
            }
            return arr
        }

        let moduleExportsFn: @convention(block) (UInt64) -> JSValue = { [weak self] modId in
            guard let self, let ctx = self.context else { return JSValue() }
            guard let mod = self.modules[modId] else {
                return JSValue(newArrayIn: ctx)
            }
            let exports = mod.exports()
            guard let arr = JSValue(newArrayIn: ctx) else { return JSValue(undefinedIn: ctx) }
            for (idx, exp) in exports.enumerated() {
                let obj = JSValue(newObjectIn: ctx)
                obj?.setObject(exp.name, forKeyedSubscript: "name" as NSString)
                obj?.setObject(exp.kind, forKeyedSubscript: "kind" as NSString)
                arr.setValue(obj, at: idx)
            }
            return arr
        }

        let moduleCustomSectionsFn: @convention(block) (UInt64, String) -> JSValue = { [weak self] modId, sectionName in
            guard let self, let ctx = self.context else { return JSValue() }
            guard let mod = self.modules[modId] else {
                return JSValue(newArrayIn: ctx)
            }
            let sections = mod.customSections(named: sectionName)
            guard let arr = JSValue(newArrayIn: ctx) else { return JSValue(undefinedIn: ctx) }
            for (idx, data) in sections.enumerated() {
                let ab: JSValue? = data.withUnsafeBytes { raw in
                    let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    return self.makeOwnedArrayBuffer(byteLength: data.count, copyFrom: ptr, in: ctx)
                }
                if let ab {
                    arr.setValue(ab, at: idx)
                }
            }
            return arr
        }

        let internExternRefFn: @convention(block) (JSValue) -> UInt64 = { [weak self] val in
            guard let self, let ctx = self.context else { return 0 }
            if val.isNull { return 0 }
            // Reserve fixed sentinel ID 1 for JS `undefined` to avoid unbounded table growth.
            if val.isUndefined { return 1 }
            let ctxRef = ctx.jsGlobalContextRef
            for (existingId, existingVal) in self.externRefTable {
                if JSValueIsStrictEqual(ctxRef, existingVal.jsValueRef, val.jsValueRef) {
                    return existingId
                }
            }
            let id = self.nextExternRefId
            self.nextExternRefId &+= 1
            self.externRefTable[id] = val
            return id
        }

        let instantiateFn: @convention(block) (UInt64, JSValue) -> JSValue = { [weak self] modId, bindingsVal in
            guard let self, let ctx = self.context else { return JSValue() }
            guard let mod = self.modules[modId] else {
                self.throwError(WasmEngineError(status: .runtime, message: "Invalid WebAssembly.Module"), in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }

            var bindings: [WasmImportBinding] = []
            let count = Int(bindingsVal.objectForKeyedSubscript("length")?.toInt32() ?? 0)
            for i in 0..<count {
                guard let item = bindingsVal.atIndex(i) else { continue }
                let modName = item.objectForKeyedSubscript("module")?.toString() ?? ""
                let fieldName = item.objectForKeyedSubscript("name")?.toString() ?? ""
                let kind = item.objectForKeyedSubscript("kind")?.toString() ?? ""
                switch kind {
                case "function":
                    if item.objectForKeyedSubscript("hasFuncId")?.toBool() == true,
                       let existingFuncId = item.objectForKeyedSubscript("funcId")
                    {
                        let fid = UInt64(existingFuncId.toDouble())
                        bindings.append(WasmImportBinding(module: modName, name: fieldName, kind: kind, funcId: fid))
                    } else if let fnVal = item.objectForKeyedSubscript("fn") {
                        let impId = self.nextHostImportId
                        self.nextHostImportId &+= 1
                        self.hostImportCallbacks[impId] = fnVal
                        bindings.append(WasmImportBinding(module: modName, name: fieldName, kind: kind, importId: impId))
                    }
                case "memory":
                    let memId = UInt64(item.objectForKeyedSubscript("memId")?.toDouble() ?? 0)
                    bindings.append(WasmImportBinding(module: modName, name: fieldName, kind: kind, memId: memId))
                case "table":
                    let tableId = UInt64(item.objectForKeyedSubscript("tableId")?.toDouble() ?? 0)
                    bindings.append(WasmImportBinding(module: modName, name: fieldName, kind: kind, tableId: tableId))
                case "global":
                    let globalId = UInt64(item.objectForKeyedSubscript("globalId")?.toDouble() ?? 0)
                    bindings.append(WasmImportBinding(module: modName, name: fieldName, kind: kind, globalId: globalId))
                default:
                    break
                }
            }

            // Capture expected result types of imported functions for return value decoding inside host calls.
            var importResultKinds: [UInt64: [WasmValueKind]] = [:]
            let modImports = mod.imports()
            for b in bindings where b.kind == "function" {
                if let impId = b.importId,
                   let desc = modImports.first(where: { $0.module == b.module && $0.name == b.name && $0.kind == "function" })
                {
                    importResultKinds[impId] = desc.results ?? []
                }
            }

            let hostHandler: WasmHostCallHandler = { [weak self, weak store, importResultKinds] importId, args in
                guard let self, let store, let liveCtx = self.context else {
                    return .failure(WasmEngineError(status: .runtime, message: "Runtime or WebAssembly store closed during host import call"))
                }
                guard let jsFn = self.hostImportCallbacks[importId] else {
                    return .failure(WasmEngineError(status: .link, message: "Missing JS host function for import \(importId)"))
                }

                self.reconcileAllMemories(store: store, in: liveCtx)
                defer {
                    self.reconcileAllMemories(store: store, in: liveCtx)
                }

                var jsArgs: [JSValue] = []
                jsArgs.reserveCapacity(args.count)
                for a in args {
                    jsArgs.append(self.wasmValueToJS(a, store: store, in: liveCtx))
                }

                guard let invoker = self.jsInvokeHostFn,
                      let jsArgsArr = JSValue(newArrayIn: liveCtx)
                else {
                    return .failure(WasmEngineError(status: .runtime, message: "WebAssembly host invoker missing"))
                }
                for (idx, argVal) in jsArgs.enumerated() {
                    jsArgsArr.setValue(argVal, at: idx)
                }
                let prevLastError = self.session.lastError
                let invokeOutcome = invoker.call(withArguments: [jsFn, jsArgsArr])
                if let exc = liveCtx.exception {
                    liveCtx.exception = nil
                    self.session.lastError = prevLastError
                    self.pendingJSExceptions.append(exc)
                    let msg = exc.toString() ?? "JavaScript exception"
                    return .failure(WasmEngineError(status: .jsException, message: msg))
                }
                if invokeOutcome?.objectForKeyedSubscript("ok")?.toBool() != true {
                    let thrownVal = invokeOutcome?.objectForKeyedSubscript("error") ?? JSValue(undefinedIn: liveCtx)!
                    self.pendingJSExceptions.append(thrownVal)
                    let msg = thrownVal.toString() ?? "JavaScript exception"
                    return .failure(WasmEngineError(status: .jsException, message: msg))
                }
                let retVal = invokeOutcome?.objectForKeyedSubscript("value")

                let expectedResults = importResultKinds[importId] ?? []
                var outResults: [WasmValue] = []
                if expectedResults.count == 1, let r = retVal {
                    switch self.jsValueToWasm(r, kind: expectedResults[0], in: liveCtx) {
                    case let .success(v):
                        outResults.append(v)
                    case let .failure(err):
                        if err.status == .jsException {
                            self.session.lastError = prevLastError
                        }
                        return .failure(err)
                    }
                } else if expectedResults.count >= 2 {
                    let unpacked = self.unpackMultiResultJSValue(retVal ?? JSValue(undefinedIn: liveCtx), expectedCount: expectedResults.count, in: liveCtx)
                    switch unpacked {
                    case let .success(items):
                        for (idx, kind) in expectedResults.enumerated() {
                            switch self.jsValueToWasm(items[idx], kind: kind, in: liveCtx) {
                            case let .success(v):
                                outResults.append(v)
                            case let .failure(err):
                                if err.status == .jsException {
                                    self.session.lastError = prevLastError
                                }
                                return .failure(err)
                            }
                        }
                    case let .failure(err):
                        if err.status == .jsException {
                            self.session.lastError = prevLastError
                        }
                        return .failure(err)
                    }
                }

                return .success(outResults)
            }

            let instantiateResult = store.instantiate(module: mod, imports: bindings, hostCallHandler: hostHandler)
            self.reconcileAllMemories(store: store, in: ctx)

            switch instantiateResult {
            case let .success(exports):
                guard let arr = JSValue(newArrayIn: ctx) else { return JSValue(undefinedIn: ctx) }
                for (idx, exp) in exports.enumerated() {
                    let entry = JSValue(newObjectIn: ctx)
                    entry?.setObject(exp.name, forKeyedSubscript: "name" as NSString)
                    entry?.setObject(exp.kind, forKeyedSubscript: "kind" as NSString)
                    switch exp.kind {
                    case "function":
                        let sig = WasmFuncSignature(params: exp.params ?? [], results: exp.results ?? [])
                        let fnWrapper = self.getOrCreateFuncWrapper(funcId: exp.id, signature: sig, store: store, in: ctx)
                        entry?.setObject(fnWrapper, forKeyedSubscript: "value" as NSString)
                    case "memory":
                        let memWrapper = self.getOrCreateMemoryWrapper(memId: exp.id, in: ctx)
                        entry?.setObject(memWrapper, forKeyedSubscript: "value" as NSString)
                    case "table":
                        let tblWrapper = self.getOrCreateTableWrapper(tableId: exp.id, element: exp.element ?? "funcref", in: ctx)
                        entry?.setObject(tblWrapper, forKeyedSubscript: "value" as NSString)
                    case "global":
                        let valType = exp.valType ?? .i32
                        let glbWrapper = self.getOrCreateGlobalWrapper(
                            globalId: exp.id,
                            valType: valType,
                            mutable: exp.mutable ?? false,
                            in: ctx
                        )
                        entry?.setObject(glbWrapper, forKeyedSubscript: "value" as NSString)
                    default:
                        break
                    }
                    arr.setValue(entry, at: idx)
                }
                return arr
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
        }

        let memoryNewFn: @convention(block) (UInt32, Bool, UInt32, Bool) -> UInt64 = { [weak self] initial, hasMax, maximum, shared in
            guard let self, let ctx = self.context else { return 0 }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
            switch store.createMemory(initialPages: initial, maxPages: hasMax ? maximum : nil, shared: shared) {
            case let .success(memId):
                let box = WasmMemoryBox(memId: memId)
                if case let .success(view) = store.memoryView(memId: memId) {
                    box.lastGeneration = view.generation
                    box.lastByteLength = view.byteLength
                }
                self.memoryMap[memId] = box
                return memId
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
        }

        let registerMemoryWrapperFn: @convention(block) (UInt64, JSValue) -> Void = { [weak self] memId, wrapper in
            guard let self else { return }
            let box = self.memoryMap[memId] ?? WasmMemoryBox(memId: memId)
            box.jsWrapper = wrapper
            self.memoryMap[memId] = box
        }

        let memoryBufferFn: @convention(block) (UInt64) -> JSValue = { [weak self] memId in
            guard let self, let ctx = self.context else { return JSValue() }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            let box = self.memoryMap[memId] ?? WasmMemoryBox(memId: memId)
            self.memoryMap[memId] = box
            if let buf = self.reconcileMemory(
                box,
                store: store,
                in: ctx,
                forceCreateBuffer: true
            ) {
                return buf
            }
            return JSValue(undefinedIn: ctx)
        }

        let memoryGrowFn: @convention(block) (UInt64, UInt32) -> Int32 = { [weak self] memId, delta in
            guard let self, let ctx = self.context else { return -1 }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return -1
            }
            let box = self.memoryMap[memId] ?? WasmMemoryBox(memId: memId)
            self.memoryMap[memId] = box

            if delta > 0, case let .success(view) = store.memoryView(memId: memId) {
                let (newPages, overflow) = view.currentPages.addingReportingOverflow(delta)
                let exceedsDeclaredMax = view.maxPages >= 0 && newPages > UInt32(view.maxPages)
                let exceedsStoreMax = newPages > self.storeOptions.maxMemoryPages
                if !overflow && !exceedsDeclaredMax && !exceedsStoreMax {
                    self.detachBufferIfNeeded(box.jsBuffer, in: ctx)
                    box.jsBuffer = nil
                }
            }

            switch store.growMemory(memId: memId, deltaPages: delta) {
            case let .success(prev):
                if delta > 0, case let .success(view) = store.memoryView(memId: memId) {
                    box.lastGeneration = view.generation
                    box.lastByteLength = view.byteLength
                }
                return prev
            case let .failure(err):
                self.throwError(err, in: ctx)
                return -1
            }
        }

        let tableNewFn: @convention(block) (Int32, UInt32, Bool, UInt32, JSValue) -> UInt64 = {
            [weak self] elemKindRaw, initial, hasMax, maximum, initEncoded in
            guard let self, let ctx = self.context else { return 0 }
            guard let elemKind = WasmValueKind(rawValue: elemKindRaw) else {
                self.throwError(WasmEngineError(status: .type, message: "Invalid table element type"), in: ctx)
                return 0
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
            let initVal: WasmValue
            switch self.decodeEncodedJSVal(initEncoded, expectedKind: elemKind, in: ctx) {
            case let .success(v): initVal = v
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
            switch store.createTable(
                elementKind: elemKind,
                initialLength: initial,
                maxLength: hasMax ? maximum : nil,
                initialValue: initVal
            ) {
            case let .success(tableId):
                return tableId
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
        }

        let registerTableWrapperFn: @convention(block) (UInt64, JSValue) -> Void = { [weak self] tableId, wrapper in
            self?.tableMap[tableId] = wrapper
        }

        let tableSizeFn: @convention(block) (UInt64) -> UInt32 = { [weak self] tableId in
            guard let self, let ctx = self.context else { return 0 }
            guard case let .success(store) = self.ensureStoreSession() else { return 0 }
            switch store.tableSize(tableId: tableId) {
            case let .success(sz): return sz
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
        }

        let tableGetFn: @convention(block) (UInt64, UInt32) -> JSValue = { [weak self] tableId, index in
            guard let self, let ctx = self.context else { return JSValue() }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            switch store.tableGet(tableId: tableId, index: index) {
            case let .success(val):
                return self.wasmValueToJS(val, store: store, in: ctx)
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
        }

        let tableSetFn: @convention(block) (UInt64, UInt32, Int32, JSValue) -> Void = {
            [weak self] tableId, index, elemKindRaw, encodedVal in
            guard let self, let ctx = self.context else { return }
            guard let elemKind = WasmValueKind(rawValue: elemKindRaw) else {
                self.throwError(WasmEngineError(status: .type, message: "Invalid table element type"), in: ctx)
                return
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return
            }
            let val: WasmValue
            switch self.decodeEncodedJSVal(encodedVal, expectedKind: elemKind, in: ctx) {
            case let .success(v): val = v
            case let .failure(err):
                self.throwError(err, in: ctx)
                return
            }
            if case let .failure(err) = store.tableSet(tableId: tableId, index: index, value: val) {
                self.throwError(err, in: ctx)
            }
        }

        let tableGrowFn: @convention(block) (UInt64, UInt32, Int32, JSValue) -> Int32 = {
            [weak self] tableId, delta, elemKindRaw, encodedVal in
            guard let self, let ctx = self.context else { return -1 }
            guard let elemKind = WasmValueKind(rawValue: elemKindRaw) else {
                self.throwError(WasmEngineError(status: .type, message: "Invalid table element type"), in: ctx)
                return -1
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return -1
            }
            let val: WasmValue
            switch self.decodeEncodedJSVal(encodedVal, expectedKind: elemKind, in: ctx) {
            case let .success(v): val = v
            case let .failure(err):
                self.throwError(err, in: ctx)
                return -1
            }
            switch store.tableGrow(tableId: tableId, delta: delta, initialValue: val) {
            case let .success(prev): return prev
            case let .failure(err):
                self.throwError(err, in: ctx)
                return -1
            }
        }

        let globalNewFn: @convention(block) (Int32, Bool, JSValue) -> UInt64 = {
            [weak self] kindRaw, mutable, encodedVal in
            guard let self, let ctx = self.context else { return 0 }
            guard let kind = WasmValueKind(rawValue: kindRaw) else {
                self.throwError(WasmEngineError(status: .type, message: "Invalid global value type"), in: ctx)
                return 0
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
            let val: WasmValue
            switch self.decodeEncodedJSVal(encodedVal, expectedKind: kind, in: ctx) {
            case let .success(v): val = v
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
            switch store.createGlobal(initialValue: val, mutable: mutable) {
            case let .success(id): return id
            case let .failure(err):
                self.throwError(err, in: ctx)
                return 0
            }
        }

        let registerGlobalWrapperFn: @convention(block) (UInt64, JSValue) -> Void = { [weak self] globalId, wrapper in
            self?.globalMap[globalId] = wrapper
        }

        let globalGetFn: @convention(block) (UInt64) -> JSValue = { [weak self] globalId in
            guard let self, let ctx = self.context else { return JSValue() }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            switch store.globalGet(globalId: globalId) {
            case let .success(val):
                return self.wasmValueToJS(val, store: store, in: ctx)
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
        }

        let globalSetFn: @convention(block) (UInt64, Int32, JSValue) -> Void = {
            [weak self] globalId, kindRaw, encodedVal in
            guard let self, let ctx = self.context else { return }
            guard let kind = WasmValueKind(rawValue: kindRaw) else {
                self.throwError(WasmEngineError(status: .type, message: "Invalid global value type"), in: ctx)
                return
            }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return
            }
            let val: WasmValue
            switch self.decodeEncodedJSVal(encodedVal, expectedKind: kind, in: ctx) {
            case let .success(v): val = v
            case let .failure(err):
                self.throwError(err, in: ctx)
                return
            }
            if case let .failure(err) = store.globalSet(globalId: globalId, value: val) {
                self.throwError(err, in: ctx)
            }
        }

        let callExportedFuncFn: @convention(block) (UInt64, JSValue) -> JSValue = { [weak self] funcId, encodedArgsArr in
            guard let self, let ctx = self.context else { return JSValue() }
            let store: any WebAssemblyStoreSession
            switch self.ensureStoreSession() {
            case let .success(s): store = s
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
            guard let sig = store.functionSignature(funcId: funcId) else {
                self.throwError(WasmEngineError(status: .runtime, message: "Unknown WebAssembly function"), in: ctx)
                return JSValue(undefinedIn: ctx)
            }

            var args: [WasmValue] = []
            args.reserveCapacity(sig.params.count)
            for (idx, paramKind) in sig.params.enumerated() {
                guard let item = encodedArgsArr.atIndex(idx) ?? JSValue(undefinedIn: ctx) else {
                    self.throwError(WasmEngineError(status: .runtime, message: "Missing WebAssembly argument"), in: ctx)
                    return JSValue(undefinedIn: ctx)
                }
                switch self.decodeEncodedJSVal(item, expectedKind: paramKind, in: ctx) {
                case let .success(v):
                    args.append(v)
                case let .failure(err):
                    self.throwError(err, in: ctx)
                    return JSValue(undefinedIn: ctx)
                }
            }

            self.activeCallDepth += 1
            defer {
                self.activeCallDepth -= 1
                if self.activeCallDepth == 0 {
                    let dropped = store.drainDroppedExternRefs()
                    for id in dropped {
                        self.externRefTable.removeValue(forKey: id)
                    }
                }
            }

            let callRes = store.callFunction(funcId: funcId, args: args, resultCount: sig.results.count)
            self.reconcileAllMemories(store: store, in: ctx)

            switch callRes {
            case let .success(results):
                if results.isEmpty {
                    return JSValue(undefinedIn: ctx)
                }
                if results.count == 1 {
                    return self.wasmValueToJS(results[0], store: store, in: ctx)
                }
                guard let arr = JSValue(newArrayIn: ctx) else { return JSValue(undefinedIn: ctx) }
                for (idx, r) in results.enumerated() {
                    arr.setValue(self.wasmValueToJS(r, store: store, in: ctx), at: idx)
                }
                return arr
            case let .failure(err):
                self.throwError(err, in: ctx)
                return JSValue(undefinedIn: ctx)
            }
        }

        let hooks = JSValue(newObjectIn: ctx)!
        hooks.setObject(validateFn, forKeyedSubscript: "validate" as NSString)
        hooks.setObject(compileFn, forKeyedSubscript: "compile" as NSString)
        hooks.setObject(moduleImportsFn, forKeyedSubscript: "moduleImports" as NSString)
        hooks.setObject(moduleExportsFn, forKeyedSubscript: "moduleExports" as NSString)
        hooks.setObject(moduleCustomSectionsFn, forKeyedSubscript: "moduleCustomSections" as NSString)
        hooks.setObject(internExternRefFn, forKeyedSubscript: "internExternRef" as NSString)
        hooks.setObject(instantiateFn, forKeyedSubscript: "instantiate" as NSString)
        hooks.setObject(memoryNewFn, forKeyedSubscript: "memoryNew" as NSString)
        hooks.setObject(registerMemoryWrapperFn, forKeyedSubscript: "registerMemory" as NSString)
        hooks.setObject(memoryBufferFn, forKeyedSubscript: "memoryBuffer" as NSString)
        hooks.setObject(memoryGrowFn, forKeyedSubscript: "memoryGrow" as NSString)
        hooks.setObject(tableNewFn, forKeyedSubscript: "tableNew" as NSString)
        hooks.setObject(registerTableWrapperFn, forKeyedSubscript: "registerTable" as NSString)
        hooks.setObject(tableSizeFn, forKeyedSubscript: "tableSize" as NSString)
        hooks.setObject(tableGetFn, forKeyedSubscript: "tableGet" as NSString)
        hooks.setObject(tableSetFn, forKeyedSubscript: "tableSet" as NSString)
        hooks.setObject(tableGrowFn, forKeyedSubscript: "tableGrow" as NSString)
        hooks.setObject(globalNewFn, forKeyedSubscript: "globalNew" as NSString)
        hooks.setObject(registerGlobalWrapperFn, forKeyedSubscript: "registerGlobal" as NSString)
        hooks.setObject(globalGetFn, forKeyedSubscript: "globalGet" as NSString)
        hooks.setObject(globalSetFn, forKeyedSubscript: "globalSet" as NSString)
        hooks.setObject(callExportedFuncFn, forKeyedSubscript: "callFunc" as NSString)
        return hooks
    }

    // MARK: - Zero-Copy ArrayBuffer Memory Reconciliation

    func resolveRawBuffer(bufferObjRef: JSObjectRef, in ctx: JSContext) -> WasmBufferResolution {
        let ctxRef = ctx.jsGlobalContextRef
        for box in memoryMap.values {
            guard let existingBuf = box.jsBuffer,
                  let existingRef = existingBuf.jsValueRef,
                  JSValueIsStrictEqual(ctxRef, existingRef, bufferObjRef)
            else {
                continue
            }
            if box.lastByteLength == 0 {
                return isLiveBuffer(existingBuf, expectedByteLength: 0, in: ctx)
                    ? .live(pointer: nil, byteLength: 0)
                    : .detachedOrStale
            }
            guard isLiveBuffer(existingBuf, expectedByteLength: box.lastByteLength, in: ctx),
                  case let .success(store) = ensureStoreSession(),
                  case let .success(view) = store.memoryView(memId: box.memId),
                  view.generation == box.lastGeneration,
                  view.byteLength == box.lastByteLength,
                  let ptr = view.data
            else {
                return .detachedOrStale
            }
            return .live(pointer: UnsafeMutableRawPointer(ptr), byteLength: view.byteLength)
        }
        return .notWasmBuffer
    }

    private func isLiveBuffer(_ buf: JSValue, expectedByteLength: Int, in ctx: JSContext) -> Bool {
        let ctxRef = ctx.jsGlobalContextRef
        var exc: JSValueRef?
        guard let valRef = buf.jsValueRef,
              let objRef = JSValueToObject(ctxRef, valRef, &exc),
              exc == nil
        else {
            return false
        }
        // Check JSC's internal ArrayBuffer byteLength unforgeably via the C API
        // (detached buffers report 0). Note: we intentionally avoid calling
        // JSObjectGetArrayBufferBytesPtr because it pins NoCopy buffers in JSC and
        // prevents ArrayBuffer.prototype.transfer(0) from detaching them.
        let actualLen = JSObjectGetArrayBufferByteLength(ctxRef, objRef, &exc)
        if exc != nil || actualLen != expectedByteLength {
            return false
        }
        if let detachedCheck = jsIsBufferDetached,
           detachedCheck.call(withArguments: [buf])?.toBool() == true
        {
            return false
        }
        return true
    }

    private func detachBufferIfNeeded(_ buf: JSValue?, in ctx: JSContext) {
        guard let buf, !buf.isNull, !buf.isUndefined else { return }
        if let detacher = jsDetachBuffer {
            _ = detacher.call(withArguments: [buf])
            if ctx.exception != nil {
                ctx.exception = nil
            }
        } else {
            _ = buf.invokeMethod("transfer", withArguments: [0])
            if ctx.exception != nil {
                ctx.exception = nil
            }
        }

        let ctxRef = ctx.jsGlobalContextRef
        var exc: JSValueRef?
        if let valRef = buf.jsValueRef,
           let objRef = JSValueToObject(ctxRef, valRef, &exc),
           exc == nil
        {
            let remainingLen = JSObjectGetArrayBufferByteLength(ctxRef, objRef, &exc)
            let isDetached = jsIsBufferDetached?.call(withArguments: [buf])?.toBool() ?? true
            if exc != nil || remainingLen != 0 || !isDetached {
                fputs("WebAssemblyBridge: failed to detach ArrayBuffer (remainingLen=\(remainingLen), isDetached=\(isDetached))\n", stderr)
                assertionFailure("WebAssemblyBridge failed to detach ArrayBuffer; remainingLen=\(remainingLen)")
            }
        }
    }

    private func makeOwnedArrayBuffer(
        byteLength: Int,
        copyFrom src: UnsafePointer<UInt8>?,
        in ctx: JSContext
    ) -> JSValue? {
        if byteLength == 0 {
            return jsMakeEmptyBuffer?.call(withArguments: [])
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: byteLength, alignment: 16)
        if let src {
            memcpy(rawPtr, src, byteLength)
        } else {
            memset(rawPtr, 0, byteLength)
        }
        let ctxRef = ctx.jsGlobalContextRef
        var exc: JSValueRef?
        guard let abRef = JSObjectMakeArrayBufferWithBytesNoCopy(
            ctxRef,
            rawPtr,
            byteLength,
            { ptr, _ in ptr?.deallocate() },
            nil,
            &exc
        ), exc == nil, let buf = JSValue(jsValueRef: abRef, in: ctx) else {
            rawPtr.deallocate()
            return nil
        }
        return buf
    }

    private func makeZeroCopyArrayBuffer(view: WasmMemoryView, in ctx: JSContext) -> JSValue? {
        if view.byteLength == 0 {
            guard let buf = jsMakeEmptyBuffer?.call(withArguments: []),
                  !buf.isUndefined,
                  !buf.isNull
            else {
                return nil
            }
            return buf
        }
        guard let ptr = view.data else {
            return nil
        }
        let ctxRef = ctx.jsGlobalContextRef
        var exc: JSValueRef?
        guard let abRef = JSObjectMakeArrayBufferWithBytesNoCopy(
            ctxRef,
            UnsafeMutableRawPointer(ptr),
            view.byteLength,
            { _, _ in },
            nil,
            &exc
        ), exc == nil, let buf = JSValue(jsValueRef: abRef, in: ctx) else {
            return nil
        }
        _ = jsRegisterWasmBuffer?.call(withArguments: [buf])
        return buf
    }

    @discardableResult
    private func reconcileMemory(
        _ box: WasmMemoryBox,
        store: any WebAssemblyStoreSession,
        in ctx: JSContext,
        forceCreateBuffer: Bool
    ) -> JSValue? {
        guard case let .success(view) = store.memoryView(memId: box.memId) else { return nil }
        if box.jsBuffer == nil && !forceCreateBuffer {
            box.lastGeneration = view.generation
            box.lastByteLength = view.byteLength
            return nil
        }
        if let oldBuf = box.jsBuffer {
            if !isLiveBuffer(oldBuf, expectedByteLength: box.lastByteLength, in: ctx) {
                box.jsBuffer = nil
                box.lastGeneration = view.generation
                box.lastByteLength = view.byteLength
            } else if view.generation != box.lastGeneration || view.byteLength != box.lastByteLength {
                detachBufferIfNeeded(oldBuf, in: ctx)
                box.jsBuffer = nil
                box.lastGeneration = view.generation
                box.lastByteLength = view.byteLength
            } else {
                return oldBuf
            }
        }
        guard forceCreateBuffer,
              let buf = makeZeroCopyArrayBuffer(view: view, in: ctx)
        else {
            return nil
        }
        box.jsBuffer = buf
        box.lastGeneration = view.generation
        box.lastByteLength = view.byteLength
        return buf
    }

    private func reconcileAllMemories(store: any WebAssemblyStoreSession, in ctx: JSContext) {
        for box in memoryMap.values {
            _ = reconcileMemory(box, store: store, in: ctx, forceCreateBuffer: false)
        }
    }

    // MARK: - Wrapper Object Caches (Identity Preservation)

    private func getOrCreateFuncWrapper(
        funcId: UInt64,
        signature: WasmFuncSignature,
        store _: any WebAssemblyStoreSession,
        in ctx: JSContext
    ) -> JSValue {
        if let existing = funcCache[funcId] {
            return existing
        }
        guard let factory = jsWrapExportedFunc else {
            return JSValue(undefinedIn: ctx)
        }
        let paramKinds = signature.params.map { Int($0.rawValue) }
        if let wrapped = factory.call(withArguments: [funcId, paramKinds]) {
            funcCache[funcId] = wrapped
            return wrapped
        }
        return JSValue(undefinedIn: ctx)
    }

    private func getOrCreateMemoryWrapper(memId: UInt64, in ctx: JSContext) -> JSValue {
        if let existing = memoryMap[memId]?.jsWrapper {
            return existing
        }
        let box = memoryMap[memId] ?? WasmMemoryBox(memId: memId)
        memoryMap[memId] = box
        if let ctor = jsMakeMemoryFromId,
           let wrapper = ctor.call(withArguments: [memId])
        {
            box.jsWrapper = wrapper
            return wrapper
        }
        return JSValue(undefinedIn: ctx)
    }

    private func getOrCreateTableWrapper(tableId: UInt64, element: String, in ctx: JSContext) -> JSValue {
        if let existing = tableMap[tableId] {
            return existing
        }
        if let ctor = jsMakeTableFromId,
           let wrapper = ctor.call(withArguments: [tableId, element])
        {
            tableMap[tableId] = wrapper
            return wrapper
        }
        return JSValue(undefinedIn: ctx)
    }

    private func getOrCreateGlobalWrapper(
        globalId: UInt64,
        valType: WasmValueKind,
        mutable: Bool,
        in ctx: JSContext
    ) -> JSValue {
        if let existing = globalMap[globalId] {
            return existing
        }
        if let ctor = jsMakeGlobalFromId,
           let wrapper = ctor.call(withArguments: [globalId, valType.jsTypeName, mutable])
        {
            globalMap[globalId] = wrapper
            return wrapper
        }
        return JSValue(undefinedIn: ctx)
    }

    // MARK: - Value Marshaling & Error Handling

    private func wasmValueToJS(
        _ val: WasmValue,
        store: any WebAssemblyStoreSession,
        in ctx: JSContext
    ) -> JSValue {
        switch val {
        case let .i32(v):
            return JSValue(int32: v, in: ctx)
        case let .i64(v):
            let bits = UInt64(bitPattern: v)
            let lo = UInt32(truncatingIfNeeded: bits)
            let hi = UInt32(truncatingIfNeeded: bits >> 32)
            if let makeBigInt = jsMakeBigInt64,
               let bigIntVal = makeBigInt.call(withArguments: [lo, hi])
            {
                return bigIntVal
            }
            return JSValue(double: Double(v), in: ctx)
        case let .f32(v):
            return JSValue(double: Double(v), in: ctx)
        case let .f64(v):
            return JSValue(double: v, in: ctx)
        case let .funcRef(id):
            if id == 0 {
                return JSValue(nullIn: ctx)
            }
            let sig = store.functionSignature(funcId: id) ?? WasmFuncSignature(params: [], results: [])
            return getOrCreateFuncWrapper(funcId: id, signature: sig, store: store, in: ctx)
        case let .externRef(id):
            if id == 0 {
                return JSValue(nullIn: ctx)
            }
            if id == 1 {
                return JSValue(undefinedIn: ctx)
            }
            return externRefTable[id] ?? JSValue(undefinedIn: ctx)
        }
    }

    private func jsValueToWasm(
        _ val: JSValue,
        kind: WasmValueKind,
        in ctx: JSContext
    ) -> Result<WasmValue, WasmEngineError> {
        guard let encoder = jsEncodeJSVal else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly encoder missing"))
        }
        let encoded = encoder.call(withArguments: [kind.rawValue, val])
        if let exc = ctx.exception {
            ctx.exception = nil
            pendingJSExceptions.append(exc)
            return .failure(WasmEngineError(status: .jsException, message: exc.toString() ?? "TypeError"))
        }
        guard let encoded else {
            return .failure(WasmEngineError(status: .type, message: "Failed to encode WebAssembly value"))
        }
        return decodeEncodedJSVal(encoded, expectedKind: kind, in: ctx)
    }

    private func decodeEncodedJSVal(
        _ encoded: JSValue,
        expectedKind: WasmValueKind,
        in _: JSContext
    ) -> Result<WasmValue, WasmEngineError> {
        switch expectedKind {
        case .i32:
            let v = encoded.objectForKeyedSubscript("i32")?.toInt32() ?? 0
            return .success(.i32(v))
        case .i64:
            let lo = UInt32(truncatingIfNeeded: Int64(encoded.objectForKeyedSubscript("lo")?.toDouble() ?? 0))
            let hi = UInt32(truncatingIfNeeded: Int64(encoded.objectForKeyedSubscript("hi")?.toDouble() ?? 0))
            return .success(WasmValue.fromI64Parts(lo: lo, hi: hi))
        case .f32:
            let v = Float(encoded.objectForKeyedSubscript("f32")?.toDouble() ?? 0)
            return .success(.f32(v))
        case .f64:
            let v = encoded.objectForKeyedSubscript("f64")?.toDouble() ?? 0
            return .success(.f64(v))
        case .funcRef:
            let refId = UInt64(encoded.objectForKeyedSubscript("refId")?.toDouble() ?? 0)
            return .success(.funcRef(refId))
        case .externRef:
            let refId = UInt64(encoded.objectForKeyedSubscript("refId")?.toDouble() ?? 0)
            return .success(.externRef(refId))
        }
    }

    private func unpackMultiResultJSValue(
        _ val: JSValue,
        expectedCount: Int,
        in ctx: JSContext
    ) -> Result<[JSValue], WasmEngineError> {
        guard let unpacker = jsUnpackMultiResult else {
            return .failure(WasmEngineError(status: .runtime, message: "Multi-value unpacker missing"))
        }
        let arr = unpacker.call(withArguments: [val, expectedCount])
        if let exc = ctx.exception {
            ctx.exception = nil
            pendingJSExceptions.append(exc)
            return .failure(WasmEngineError(status: .jsException, message: exc.toString() ?? "TypeError"))
        }
        guard let arr else {
            return .failure(WasmEngineError(status: .type, message: "Invalid multi-value return"))
        }
        var items: [JSValue] = []
        items.reserveCapacity(expectedCount)
        for i in 0..<expectedCount {
            items.append(arr.atIndex(i) ?? JSValue(undefinedIn: ctx))
        }
        return .success(items)
    }

    private func extractBufferSource(from value: JSValue, in ctx: JSContext) -> Data? {
        if let converter = jsToBytes {
            let normalized = converter.call(withArguments: [value])
            if ctx.exception != nil {
                ctx.exception = nil
                return nil
            }
            if let normalized {
                return JSEventLoop.extractBytes(from: normalized, in: ctx, wasmBridge: self)
            }
        }
        return JSEventLoop.extractBytes(from: value, in: ctx, wasmBridge: self)
    }

    private func throwError(_ error: WasmEngineError, in ctx: JSContext) {
        if error.status == .jsException, let exc = pendingJSExceptions.popLast() {
            ctx.exception = exc
            return
        }
        if let maker = jsMakeError,
           let errObj = maker.call(withArguments: [error.status.rawValue, error.message])
        {
            ctx.exception = errObj
            return
        }
        ctx.exception = JSValue(newErrorFromMessage: error.message, in: ctx)
    }

    // MARK: - Inline JS `globalThis.WebAssembly` Shim

    private static let shimJS = #"""
    (function(global, native) {
        "use strict";

        var VAL_I32 = 0;
        var VAL_I64 = 1;
        var VAL_F32 = 2;
        var VAL_F64 = 3;
        var VAL_FUNCREF = 4;
        var VAL_EXTERNREF = 5;

        // Capture intrinsic ArrayBuffer prototype descriptors & transfer before user JS executes
        // so spoofed own/prototype properties on `buf.detached` or `buf.transfer` cannot bypass checks.
        var ReflectApply = Reflect.apply;
        var nativeArrayBuffer = ArrayBuffer;
        var nativeUint8Array = Uint8Array;
        var nativeTypedArraySet = Uint8Array.prototype.set;
        var nativeAbTransfer = ArrayBuffer.prototype.transfer;
        var nativeAbTransferToFixedLength = ArrayBuffer.prototype.transferToFixedLength;
        var nativeAbByteLengthDesc = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength");
        var nativeAbByteLengthGet = nativeAbByteLengthDesc ? nativeAbByteLengthDesc.get : null;
        var nativeAbDetachedDesc = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "detached");
        var nativeAbDetachedGet = nativeAbDetachedDesc ? nativeAbDetachedDesc.get : null;

        // Private WeakMaps/WeakSet keep all wrapper IDs & metadata hidden and unforgeable.
        var wasmBuffers = new WeakSet();
        var moduleIds = new WeakMap();
        var memIds = new WeakMap();
        var tableIds = new WeakMap();
        var tableElemKinds = new WeakMap();
        var globalIds = new WeakMap();
        var globalKinds = new WeakMap();
        var globalMutables = new WeakMap();
        var funcIds = new WeakMap();

        function registerWasmBuffer(buf) {
            if (buf && typeof buf === "object") {
                wasmBuffers.add(buf);
            }
        }

        function makeEmptyBuffer() {
            return new nativeArrayBuffer(0);
        }

        function toIndexStrict(val) {
            if (val === undefined) return 0;
            var n = Number(val);
            if (Number.isNaN(n) || n === 0) return 0;
            if (!Number.isFinite(n)) throw new RangeError("Invalid array buffer length");
            var intVal = Math.trunc(n);
            if (intVal < 0 || intVal > 9007199254740991) {
                throw new RangeError("Invalid array buffer length");
            }
            return intVal;
        }

        function isBufferDetached(buf) {
            if (!buf || typeof buf !== "object") return false;
            if (nativeAbDetachedGet) {
                try {
                    return Boolean(ReflectApply(nativeAbDetachedGet, buf, []));
                } catch (_e) {
                    return true;
                }
            }
            return Boolean(buf.detached);
        }

        function detachBuffer(buf) {
            if (!buf || isBufferDetached(buf)) return;
            if (nativeAbTransfer) {
                ReflectApply(nativeAbTransfer, buf, [0]);
            } else if (typeof buf.transfer === "function") {
                buf.transfer(0);
            }
        }

        function wrapAbTransfer(origFn, fnName) {
            if (typeof origFn !== "function") return;
            var wrapped = function() {
                if (!this || typeof this !== "object" || !wasmBuffers.has(this)) {
                    return ReflectApply(origFn, this, arguments);
                }
                if (isBufferDetached(this)) {
                    return ReflectApply(origFn, this, []);
                }
                var curLen = nativeAbByteLengthGet ? ReflectApply(nativeAbByteLengthGet, this, []) : this.byteLength;
                var targetLen = (arguments.length === 0 || arguments[0] === undefined)
                    ? curLen
                    : toIndexStrict(arguments[0]);
                if (isBufferDetached(this)) {
                    return ReflectApply(origFn, this, [targetLen]);
                }
                if (targetLen === curLen && curLen > 0) {
                    var copy = new nativeArrayBuffer(curLen);
                    ReflectApply(nativeTypedArraySet, new nativeUint8Array(copy), [new nativeUint8Array(this)]);
                    ReflectApply(nativeAbTransfer, this, [0]);
                    return copy;
                }
                return ReflectApply(origFn, this, [targetLen]);
            };
            Object.defineProperty(wrapped, "name", { value: fnName, configurable: true });
            Object.defineProperty(wrapped, "length", { value: 0, configurable: true });
            Object.defineProperty(ArrayBuffer.prototype, fnName, {
                value: wrapped,
                writable: true,
                enumerable: false,
                configurable: true
            });
        }

        wrapAbTransfer(nativeAbTransfer, "transfer");
        wrapAbTransfer(nativeAbTransferToFixedLength, "transferToFixedLength");

        function makeWasmErrorClass(name) {
            function WasmError(message) {
                if (!(this instanceof WasmError)) {
                    return new WasmError(message);
                }
                var msg = message === undefined ? "" : String(message);
                var base = new Error(msg);
                this.message = msg;
                if (base.stack) {
                    this.stack = base.stack;
                }
            }
            WasmError.prototype = Object.create(Error.prototype);
            WasmError.prototype.constructor = WasmError;
            WasmError.prototype.name = name;
            return WasmError;
        }

        var CompileError = makeWasmErrorClass("CompileError");
        var LinkError = makeWasmErrorClass("LinkError");
        var RuntimeError = makeWasmErrorClass("RuntimeError");

        function makeError(status, message) {
            switch (status) {
                case 1: return new CompileError(message);
                case 2: return new LinkError(message);
                case 4: return new RangeError(message);
                case 5: return new TypeError(message);
                default: return new RuntimeError(message);
            }
        }

        function makeBigInt64(lo, hi) {
            return BigInt.asIntN(64, (BigInt(hi >>> 0) << 32n) | BigInt(lo >>> 0));
        }

        function invokeHostFn(fn, args) {
            try {
                return { ok: true, value: fn.apply(undefined, args) };
            } catch (e) {
                return { ok: false, error: e };
            }
        }

        function toBytes(src) {
            if (src instanceof ArrayBuffer) {
                if (isBufferDetached(src)) throw new TypeError("ArrayBuffer is detached");
                return src;
            }
            if (ArrayBuffer.isView(src)) {
                if (src.buffer && isBufferDetached(src.buffer)) throw new TypeError("ArrayBuffer is detached");
                return new Uint8Array(src.buffer, src.byteOffset, src.byteLength);
            }
            throw new TypeError("Expected BufferSource (ArrayBuffer or ArrayBufferView)");
        }

        function encodeJSVal(kind, val) {
            switch (kind) {
                case VAL_I32:
                    return { kind: VAL_I32, i32: (+val) | 0 };
                case VAL_I64:
                    if (typeof val !== "bigint") {
                        throw new TypeError("Cannot convert non-BigInt value to i64");
                    }
                    return {
                        kind: VAL_I64,
                        lo: Number(val & 0xffffffffn) >>> 0,
                        hi: Number((val >> 32n) & 0xffffffffn) >>> 0
                    };
                case VAL_F32:
                    return { kind: VAL_F32, f32: Math.fround(+val) };
                case VAL_F64:
                    return { kind: VAL_F64, f64: +val };
                case VAL_FUNCREF:
                    if (val === null) return { kind: VAL_FUNCREF, refId: 0 };
                    if (typeof val === "function" && funcIds.has(val)) {
                        return { kind: VAL_FUNCREF, refId: funcIds.get(val) };
                    }
                    throw new TypeError("Value must be null or an exported WebAssembly function");
                case VAL_EXTERNREF:
                    if (val === null) return { kind: VAL_EXTERNREF, refId: 0 };
                    return { kind: VAL_EXTERNREF, refId: native.internExternRef(val) };
                default:
                    throw new TypeError("Unknown WebAssembly value kind: " + kind);
            }
        }

        function unpackMultiResult(val, expectedCount) {
            if (val === null || val === undefined || typeof val !== "object") {
                throw new TypeError("Expected iterable result for multi-value WebAssembly return");
            }
            var arr = Array.from(val);
            if (arr.length !== expectedCount) {
                throw new TypeError("Expected " + expectedCount + " return values, got " + arr.length);
            }
            return arr;
        }

        function parseValTypeName(name) {
            switch (name) {
                case "i32": return VAL_I32;
                case "i64": return VAL_I64;
                case "f32": return VAL_F32;
                case "f64": return VAL_F64;
                case "anyfunc":
                case "funcref":
                    return VAL_FUNCREF;
                case "externref":
                    return VAL_EXTERNREF;
                default:
                    throw new TypeError("Invalid WebAssembly value type: " + String(name));
            }
        }

        function parseRefTypeName(name) {
            if (name === "anyfunc" || name === "funcref") return VAL_FUNCREF;
            if (name === "externref") return VAL_EXTERNREF;
            throw new TypeError("Invalid WebAssembly table element type: " + String(name));
        }

        function toUInt32Strict(val, label) {
            var n = +val;
            if (!Number.isFinite(n) || n < 0 || n > 4294967295) {
                throw new RangeError(label + " out of uint32 range");
            }
            return Math.trunc(n) >>> 0;
        }

        function defaultValueForKind(kind) {
            switch (kind) {
                case VAL_I32: return 0;
                case VAL_I64: return 0n;
                case VAL_F32: return 0;
                case VAL_F64: return 0;
                case VAL_FUNCREF: return null;
                case VAL_EXTERNREF: return undefined;
                default: return undefined;
            }
        }

        function wrapExportedFunc(funcId, paramKinds) {
            var fn = function() {
                var encoded = new Array(paramKinds.length);
                for (var i = 0; i < paramKinds.length; i++) {
                    encoded[i] = encodeJSVal(paramKinds[i], i < arguments.length ? arguments[i] : undefined);
                }
                return native.callFunc(funcId, encoded);
            };
            funcIds.set(fn, funcId);
            Object.defineProperty(fn, "length", { value: paramKinds.length, configurable: true });
            Object.defineProperty(fn, "name", { value: String(funcId), configurable: true });
            return fn;
        }

        // --- Module ---
        function Module(bytes) {
            if (!(this instanceof Module)) {
                throw new TypeError("Constructor WebAssembly.Module requires 'new'");
            }
            var modId = native.compile(bytes);
            moduleIds.set(this, modId);
        }
        Module.exports = function(moduleObject) {
            if (!(moduleObject instanceof Module) || !moduleIds.has(moduleObject)) {
                throw new TypeError("WebAssembly.Module.exports requires a WebAssembly.Module");
            }
            return native.moduleExports(moduleIds.get(moduleObject));
        };
        Module.imports = function(moduleObject) {
            if (!(moduleObject instanceof Module) || !moduleIds.has(moduleObject)) {
                throw new TypeError("WebAssembly.Module.imports requires a WebAssembly.Module");
            }
            return native.moduleImports(moduleIds.get(moduleObject)).map(function(item) {
                return { module: item.module, name: item.name, kind: item.kind };
            });
        };
        Module.customSections = function(moduleObject, sectionName) {
            if (!(moduleObject instanceof Module) || !moduleIds.has(moduleObject)) {
                throw new TypeError("WebAssembly.Module.customSections requires a WebAssembly.Module");
            }
            if (typeof sectionName === "symbol") {
                throw new TypeError("Cannot convert a Symbol value to a string");
            }
            return native.moduleCustomSections(moduleIds.get(moduleObject), String(sectionName));
        };
        Object.defineProperty(Module.prototype, Symbol.toStringTag, {
            value: "WebAssembly.Module",
            configurable: true
        });

        // --- Memory ---
        function Memory(descriptor) {
            if (!(this instanceof Memory)) {
                throw new TypeError("Constructor WebAssembly.Memory requires 'new'");
            }
            if (!descriptor || typeof descriptor !== "object") {
                throw new TypeError("WebAssembly.Memory descriptor must be an object");
            }
            var initial = toUInt32Strict(descriptor.initial, "initial");
            var hasMax = descriptor.maximum !== undefined;
            var maximum = hasMax ? toUInt32Strict(descriptor.maximum, "maximum") : 0;
            if (hasMax && initial > maximum) {
                throw new RangeError("Memory initial pages exceed maximum");
            }
            var shared = Boolean(descriptor.shared);
            var memId = native.memoryNew(initial, hasMax, maximum, shared);
            memIds.set(this, memId);
            native.registerMemory(memId, this);
        }
        function makeMemoryFromId(memId) {
            var inst = Object.create(Memory.prototype);
            memIds.set(inst, memId);
            return inst;
        }
        Object.defineProperty(Memory.prototype, "buffer", {
            configurable: true,
            enumerable: true,
            get: function() {
                if (!this || !memIds.has(this)) {
                    throw new TypeError("Receiver is not a WebAssembly.Memory");
                }
                return native.memoryBuffer(memIds.get(this));
            }
        });
        Memory.prototype.grow = function(delta) {
            if (!this || !memIds.has(this)) {
                throw new TypeError("Receiver is not a WebAssembly.Memory");
            }
            var d = toUInt32Strict(delta, "delta");
            return native.memoryGrow(memIds.get(this), d);
        };
        Object.defineProperty(Memory.prototype, Symbol.toStringTag, {
            value: "WebAssembly.Memory",
            configurable: true
        });

        // --- Table ---
        function Table(descriptor, value) {
            if (!(this instanceof Table)) {
                throw new TypeError("Constructor WebAssembly.Table requires 'new'");
            }
            if (!descriptor || typeof descriptor !== "object") {
                throw new TypeError("WebAssembly.Table descriptor must be an object");
            }
            var elemKind = parseRefTypeName(descriptor.element);
            var initial = toUInt32Strict(descriptor.initial, "initial");
            var hasMax = descriptor.maximum !== undefined;
            var maximum = hasMax ? toUInt32Strict(descriptor.maximum, "maximum") : 0;
            if (hasMax && initial > maximum) {
                throw new RangeError("Table initial length exceeds maximum");
            }
            var initJS = arguments.length < 2 ? defaultValueForKind(elemKind) : value;
            var encodedInit = encodeJSVal(elemKind, initJS);
            var tableId = native.tableNew(elemKind, initial, hasMax, maximum, encodedInit);
            tableIds.set(this, tableId);
            tableElemKinds.set(this, elemKind);
            native.registerTable(tableId, this);
        }
        function makeTableFromId(tableId, elementName) {
            var inst = Object.create(Table.prototype);
            var elemKind = parseRefTypeName(elementName);
            tableIds.set(inst, tableId);
            tableElemKinds.set(inst, elemKind);
            return inst;
        }
        Object.defineProperty(Table.prototype, "length", {
            configurable: true,
            enumerable: true,
            get: function() {
                if (!this || !tableIds.has(this)) {
                    throw new TypeError("Receiver is not a WebAssembly.Table");
                }
                return native.tableSize(tableIds.get(this));
            }
        });
        Table.prototype.get = function(index) {
            if (!this || !tableIds.has(this)) {
                throw new TypeError("Receiver is not a WebAssembly.Table");
            }
            var idx = toUInt32Strict(index, "index");
            return native.tableGet(tableIds.get(this), idx);
        };
        Table.prototype.set = function(index, value) {
            if (!this || !tableIds.has(this)) {
                throw new TypeError("Receiver is not a WebAssembly.Table");
            }
            var idx = toUInt32Strict(index, "index");
            var elemKind = tableElemKinds.get(this);
            var valJS = arguments.length < 2 ? defaultValueForKind(elemKind) : value;
            var encoded = encodeJSVal(elemKind, valJS);
            native.tableSet(tableIds.get(this), idx, elemKind, encoded);
        };
        Table.prototype.grow = function(delta, value) {
            if (!this || !tableIds.has(this)) {
                throw new TypeError("Receiver is not a WebAssembly.Table");
            }
            var d = toUInt32Strict(delta, "delta");
            var elemKind = tableElemKinds.get(this);
            var valJS = arguments.length < 2 ? defaultValueForKind(elemKind) : value;
            var encoded = encodeJSVal(elemKind, valJS);
            return native.tableGrow(tableIds.get(this), d, elemKind, encoded);
        };
        Object.defineProperty(Table.prototype, Symbol.toStringTag, {
            value: "WebAssembly.Table",
            configurable: true
        });

        // --- Global ---
        function Global(descriptor, value) {
            if (!(this instanceof Global)) {
                throw new TypeError("Constructor WebAssembly.Global requires 'new'");
            }
            if (!descriptor || typeof descriptor !== "object") {
                throw new TypeError("WebAssembly.Global descriptor must be an object");
            }
            var kind = parseValTypeName(descriptor.value);
            var mutable = Boolean(descriptor.mutable);
            var valJS = (arguments.length < 2 || value === undefined) ? defaultValueForKind(kind) : value;
            var encoded = encodeJSVal(kind, valJS);
            var globalId = native.globalNew(kind, mutable, encoded);
            globalIds.set(this, globalId);
            globalKinds.set(this, kind);
            globalMutables.set(this, mutable);
            native.registerGlobal(globalId, this);
        }
        function makeGlobalFromId(globalId, typeName, mutable) {
            var inst = Object.create(Global.prototype);
            var kind = parseValTypeName(typeName);
            globalIds.set(inst, globalId);
            globalKinds.set(inst, kind);
            globalMutables.set(inst, Boolean(mutable));
            return inst;
        }
        Object.defineProperty(Global.prototype, "value", {
            configurable: true,
            enumerable: true,
            get: function() {
                if (!this || !globalIds.has(this)) {
                    throw new TypeError("Receiver is not a WebAssembly.Global");
                }
                return native.globalGet(globalIds.get(this));
            },
            set: function(v) {
                if (!this || !globalIds.has(this)) {
                    throw new TypeError("Receiver is not a WebAssembly.Global");
                }
                if (!globalMutables.get(this)) {
                    throw new TypeError("Cannot assign to immutable WebAssembly.Global");
                }
                var kind = globalKinds.get(this);
                var encoded = encodeJSVal(kind, v);
                native.globalSet(globalIds.get(this), kind, encoded);
            }
        });
        Global.prototype.valueOf = function() {
            return this.value;
        };
        Object.defineProperty(Global.prototype, Symbol.toStringTag, {
            value: "WebAssembly.Global",
            configurable: true
        });

        // --- Instance ---
        function Instance(moduleObject, importObject) {
            if (!(this instanceof Instance)) {
                throw new TypeError("Constructor WebAssembly.Instance requires 'new'");
            }
            if (!(moduleObject instanceof Module) || !moduleIds.has(moduleObject)) {
                throw new TypeError("WebAssembly.Instance requires a WebAssembly.Module");
            }
            var modId = moduleIds.get(moduleObject);
            var rawImports = native.moduleImports(modId);
            if (importObject !== undefined && (typeof importObject !== "object" || importObject === null)) {
                throw new TypeError("importObject must be an object");
            }
            if (rawImports.length > 0 && (importObject === undefined || importObject === null)) {
                throw new TypeError("importObject must be an object when module has imports");
            }

            var bindings = [];
            for (var i = 0; i < rawImports.length; i++) {
                var imp = rawImports[i];
                var modNs = importObject[imp.module];
                if (modNs === undefined || modNs === null || (typeof modNs !== "object" && typeof modNs !== "function")) {
                    throw new TypeError("Import module '" + imp.module + "' is not an object");
                }
                var val = modNs[imp.name];
                if (imp.kind === "function") {
                    if (typeof val !== "function") {
                        throw new LinkError("Import '" + imp.module + "." + imp.name + "' must be a function");
                    }
                    if (funcIds.has(val)) {
                        bindings.push({ module: imp.module, name: imp.name, kind: "function", hasFuncId: true, funcId: funcIds.get(val) });
                    } else {
                        bindings.push({ module: imp.module, name: imp.name, kind: "function", hasFuncId: false, fn: val });
                    }
                } else if (imp.kind === "memory") {
                    if (!(val instanceof Memory) || !memIds.has(val)) {
                        throw new LinkError("Import '" + imp.module + "." + imp.name + "' must be a WebAssembly.Memory");
                    }
                    bindings.push({ module: imp.module, name: imp.name, kind: "memory", memId: memIds.get(val) });
                } else if (imp.kind === "table") {
                    if (!(val instanceof Table) || !tableIds.has(val)) {
                        throw new LinkError("Import '" + imp.module + "." + imp.name + "' must be a WebAssembly.Table");
                    }
                    bindings.push({ module: imp.module, name: imp.name, kind: "table", tableId: tableIds.get(val) });
                } else if (imp.kind === "global") {
                    if (val instanceof Global && globalIds.has(val)) {
                        bindings.push({ module: imp.module, name: imp.name, kind: "global", globalId: globalIds.get(val) });
                    } else if (typeof val === "number" || typeof val === "bigint") {
                        var g;
                        try {
                            g = new Global({ value: imp.__valType || "i32", mutable: false }, val);
                        } catch (e) {
                            throw new LinkError(e && e.message ? e.message : "Invalid global import value");
                        }
                        bindings.push({ module: imp.module, name: imp.name, kind: "global", globalId: globalIds.get(g) });
                    } else {
                        throw new LinkError("Import '" + imp.module + "." + imp.name + "' must be a WebAssembly.Global or number/bigint");
                    }
                }
            }

            var rawExports = native.instantiate(modId, bindings);
            var exportsObj = Object.create(null);
            for (var j = 0; j < rawExports.length; j++) {
                var exp = rawExports[j];
                Object.defineProperty(exportsObj, exp.name, {
                    value: exp.value,
                    enumerable: true,
                    writable: false,
                    configurable: false
                });
            }
            Object.freeze(exportsObj);
            Object.defineProperty(this, "exports", {
                value: exportsObj,
                enumerable: true,
                writable: false,
                configurable: false
            });
        }
        Object.defineProperty(Instance.prototype, Symbol.toStringTag, {
            value: "WebAssembly.Instance",
            configurable: true
        });

        // --- Streaming & Async Functions ---
        function trackPromise(p) {
            if (typeof global.__vaTrackRejection === "function") {
                return global.__vaTrackRejection(p);
            }
            return p;
        }

        function validate(bytes) {
            return Boolean(native.validate(bytes));
        }

        function compile(bytes) {
            return trackPromise(Promise.resolve().then(function() {
                return new Module(bytes);
            }));
        }

        function instantiate(bytesOrModule, importObject) {
            return trackPromise(Promise.resolve().then(function() {
                if (bytesOrModule instanceof Module) {
                    return new Instance(bytesOrModule, importObject);
                }
                var mod = new Module(bytesOrModule);
                var inst = new Instance(mod, importObject);
                return { module: mod, instance: inst };
            }));
        }

        function validateWasmResponse(resp) {
            if (!resp || typeof resp !== "object" || typeof resp.arrayBuffer !== "function" || !resp.headers || typeof resp.headers.get !== "function") {
                throw new TypeError("WebAssembly streaming requires a Response or Promise<Response>");
            }
            if (resp.bodyUsed) {
                throw new TypeError("Response body is already used");
            }
            if (!resp.ok) {
                throw new TypeError("HTTP error " + resp.status + " while fetching WebAssembly module");
            }
            var ct = String(resp.headers.get("content-type") || "");
            var mime = ct.split(";")[0].trim().toLowerCase();
            if (mime !== "application/wasm") {
                throw new TypeError("Invalid WebAssembly MIME type '" + mime + "' (expected 'application/wasm')");
            }
            return resp.arrayBuffer();
        }

        function compileStreaming(source) {
            return trackPromise(Promise.resolve(source).then(validateWasmResponse).then(function(buf) {
                return compile(buf);
            }));
        }

        function instantiateStreaming(source, importObject) {
            return trackPromise(Promise.resolve(source).then(validateWasmResponse).then(function(buf) {
                return instantiate(buf, importObject);
            }));
        }

        var WebAssemblyNS = {
            validate: validate,
            compile: compile,
            compileStreaming: compileStreaming,
            instantiate: instantiate,
            instantiateStreaming: instantiateStreaming,
            Module: Module,
            Instance: Instance,
            Memory: Memory,
            Table: Table,
            Global: Global,
            CompileError: CompileError,
            LinkError: LinkError,
            RuntimeError: RuntimeError
        };
        Object.defineProperty(WebAssemblyNS, Symbol.toStringTag, {
            value: "WebAssembly",
            configurable: true
        });

        Object.defineProperty(global, "WebAssembly", {
            value: WebAssemblyNS,
            writable: true,
            enumerable: false,
            configurable: true
        });

        return {
            makeError: makeError,
            makeBigInt64: makeBigInt64,
            invokeHostFn: invokeHostFn,
            detachBuffer: detachBuffer,
            isBufferDetached: isBufferDetached,
            toBytes: toBytes,
            encodeJSVal: encodeJSVal,
            unpackMultiResult: unpackMultiResult,
            wrapExportedFunc: wrapExportedFunc,
            makeMemoryFromId: makeMemoryFromId,
            makeTableFromId: makeTableFromId,
            makeGlobalFromId: makeGlobalFromId,
            registerWasmBuffer: registerWasmBuffer,
            makeEmptyBuffer: makeEmptyBuffer
        };
    })
    """#
}
