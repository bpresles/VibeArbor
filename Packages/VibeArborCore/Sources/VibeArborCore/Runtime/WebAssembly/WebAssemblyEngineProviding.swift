import Foundation

/// WebAssembly value kind matching `VibeArborWasmValKind`.
public enum WasmValueKind: Int32, Codable, Sendable, Equatable {
    case i32 = 0
    case i64 = 1
    case f32 = 2
    case f64 = 3
    case funcRef = 4
    case externRef = 5

    public var jsTypeName: String {
        switch self {
        case .i32: return "i32"
        case .i64: return "i64"
        case .f32: return "f32"
        case .f64: return "f64"
        case .funcRef: return "anyfunc"
        case .externRef: return "externref"
        }
    }

    public init?(jsTypeName: String) {
        switch jsTypeName {
        case "i32": self = .i32
        case "i64": self = .i64
        case "f32": self = .f32
        case "f64": self = .f64
        case "anyfunc", "funcref": self = .funcRef
        case "externref": self = .externRef
        default: return nil
        }
    }
}

/// Runtime WebAssembly value passed across the Swift <-> Rust FFI boundary.
public enum WasmValue: Sendable, Equatable {
    case i32(Int32)
    case i64(Int64)
    case f32(Float)
    case f64(Double)
    case funcRef(UInt64)
    case externRef(UInt64)

    public var kind: WasmValueKind {
        switch self {
        case .i32: return .i32
        case .i64: return .i64
        case .f32: return .f32
        case .f64: return .f64
        case .funcRef: return .funcRef
        case .externRef: return .externRef
        }
    }

    public static func defaultValue(for kind: WasmValueKind) -> WasmValue {
        switch kind {
        case .i32: return .i32(0)
        case .i64: return .i64(0)
        case .f32: return .f32(0)
        case .f64: return .f64(0)
        case .funcRef: return .funcRef(0)
        case .externRef: return .externRef(0)
        }
    }

    public static func fromI64Parts(lo: UInt32, hi: UInt32) -> WasmValue {
        let bits = (UInt64(hi) << 32) | UInt64(lo)
        return .i64(Int64(bitPattern: bits))
    }

    public var i64Parts: (lo: UInt32, hi: UInt32)? {
        guard case let .i64(val) = self else { return nil }
        let bits = UInt64(bitPattern: val)
        return (UInt32(truncatingIfNeeded: bits), UInt32(truncatingIfNeeded: bits >> 32))
    }
}

/// Status code matching `VibeArborWasmStatus`.
public enum WasmStatus: Int32, Codable, Sendable, Equatable {
    case ok = 0
    case compile = 1
    case link = 2
    case runtime = 3
    case range = 4
    case type = 5
    case jsException = 6
    case panic = -99
}

/// Error returned by `WebAssemblyEngineProviding` / `WebAssemblyStoreSession`.
public struct WasmEngineError: Error, LocalizedError, Sendable, Equatable {
    public let status: WasmStatus
    public let message: String

    public init(status: WasmStatus, message: String) {
        self.status = status
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Snapshot of a linear memory buffer and growth generation counter.
public struct WasmMemoryView: @unchecked Sendable, Equatable {
    public let data: UnsafeMutablePointer<UInt8>?
    public let byteLength: Int
    public let currentPages: UInt32
    public let maxPages: Int32
    public let generation: UInt64

    public init(
        data: UnsafeMutablePointer<UInt8>?,
        byteLength: Int,
        currentPages: UInt32,
        maxPages: Int32,
        generation: UInt64
    ) {
        self.data = data
        self.byteLength = byteLength
        self.currentPages = currentPages
        self.maxPages = maxPages
        self.generation = generation
    }
}

/// Bounded resource configuration for a `WebAssemblyStoreSession`.
public struct WasmStoreOptions: Codable, Sendable, Equatable {
    /// Default fuel budget per top-level call. `resvg.wasm` 1200x630 PNG rendering
    /// consumes >2B fuel in pure non-JIT interpretation; 100B handles real workloads
    /// while bounding runaway infinite loops cleanly.
    public static let defaultFuelPerCall: UInt64 = 100_000_000_000

    public var maxMemoryPages: UInt32
    public var maxTableElements: UInt32
    public var maxInstances: UInt32
    public var maxModuleBytes: Int
    public var fuelPerCall: UInt64
    public var maxHostCallDepth: UInt32

    public init(
        maxMemoryPages: UInt32 = 4_096,
        maxTableElements: UInt32 = 100_000,
        maxInstances: UInt32 = 64,
        maxModuleBytes: Int = 64 * 1024 * 1024,
        fuelPerCall: UInt64 = WasmStoreOptions.defaultFuelPerCall,
        maxHostCallDepth: UInt32 = 128
    ) {
        self.maxMemoryPages = maxMemoryPages
        self.maxTableElements = maxTableElements
        self.maxInstances = maxInstances
        self.maxModuleBytes = maxModuleBytes
        self.fuelPerCall = fuelPerCall
        self.maxHostCallDepth = maxHostCallDepth
    }
}

/// Descriptor for an imported symbol declared by a compiled module.
public struct WasmImportDescriptor: Codable, Sendable, Equatable {
    public let module: String
    public let name: String
    public let kind: String
    public let params: [WasmValueKind]?
    public let results: [WasmValueKind]?
    public let element: String?
    public let min: UInt64?
    public let max: UInt64?
    public let valType: WasmValueKind?
    public let mutable: Bool?

    public init(
        module: String,
        name: String,
        kind: String,
        params: [WasmValueKind]? = nil,
        results: [WasmValueKind]? = nil,
        element: String? = nil,
        min: UInt64? = nil,
        max: UInt64? = nil,
        valType: WasmValueKind? = nil,
        mutable: Bool? = nil
    ) {
        self.module = module
        self.name = name
        self.kind = kind
        self.params = params
        self.results = results
        self.element = element
        self.min = min
        self.max = max
        self.valType = valType
        self.mutable = mutable
    }
}

/// Descriptor for an exported symbol declared by a compiled module.
public struct WasmExportDescriptor: Codable, Sendable, Equatable {
    public let name: String
    public let kind: String
    public let params: [WasmValueKind]?
    public let results: [WasmValueKind]?
    public let element: String?
    public let min: UInt64?
    public let max: UInt64?
    public let valType: WasmValueKind?
    public let mutable: Bool?

    public init(
        name: String,
        kind: String,
        params: [WasmValueKind]? = nil,
        results: [WasmValueKind]? = nil,
        element: String? = nil,
        min: UInt64? = nil,
        max: UInt64? = nil,
        valType: WasmValueKind? = nil,
        mutable: Bool? = nil
    ) {
        self.name = name
        self.kind = kind
        self.params = params
        self.results = results
        self.element = element
        self.min = min
        self.max = max
        self.valType = valType
        self.mutable = mutable
    }
}

/// Binding supplied to `instantiate(...)` for a single module import.
public struct WasmImportBinding: Codable, Sendable, Equatable {
    public let module: String
    public let name: String
    public let kind: String
    public let importId: UInt64?
    public let funcId: UInt64?
    public let memId: UInt64?
    public let tableId: UInt64?
    public let globalId: UInt64?

    public init(
        module: String,
        name: String,
        kind: String,
        importId: UInt64? = nil,
        funcId: UInt64? = nil,
        memId: UInt64? = nil,
        tableId: UInt64? = nil,
        globalId: UInt64? = nil
    ) {
        self.module = module
        self.name = name
        self.kind = kind
        self.importId = importId
        self.funcId = funcId
        self.memId = memId
        self.tableId = tableId
        self.globalId = globalId
    }
}

/// Runtime export handle returned by `instantiate(...)`.
public struct WasmInstantiatedExport: Codable, Sendable, Equatable {
    public let name: String
    public let kind: String
    public let id: UInt64
    public let params: [WasmValueKind]?
    public let results: [WasmValueKind]?
    public let element: String?
    public let valType: WasmValueKind?
    public let mutable: Bool?

    public init(
        name: String,
        kind: String,
        id: UInt64,
        params: [WasmValueKind]? = nil,
        results: [WasmValueKind]? = nil,
        element: String? = nil,
        valType: WasmValueKind? = nil,
        mutable: Bool? = nil
    ) {
        self.name = name
        self.kind = kind
        self.id = id
        self.params = params
        self.results = results
        self.element = element
        self.valType = valType
        self.mutable = mutable
    }
}

/// Function type signature metadata.
public struct WasmFuncSignature: Codable, Sendable, Equatable {
    public let params: [WasmValueKind]
    public let results: [WasmValueKind]

    public init(params: [WasmValueKind], results: [WasmValueKind]) {
        self.params = params
        self.results = results
    }
}

/// Callback invoked synchronously on the store's owner thread when WASM calls a JS host import.
public typealias WasmHostCallHandler = @Sendable (_ importId: UInt64, _ args: [WasmValue]) -> Result<[WasmValue], WasmEngineError>

/// Compiled WebAssembly module handle.
public protocol WebAssemblyCompiledModule: AnyObject, Sendable {
    func imports() -> [WasmImportDescriptor]
    func exports() -> [WasmExportDescriptor]
    func customSections(named name: String) -> [Data]
}

/// Per-`JSSession` isolated WebAssembly store handle.
public protocol WebAssemblyStoreSession: AnyObject, Sendable {
    func compileModule(_ bytes: Data) -> Result<any WebAssemblyCompiledModule, WasmEngineError>
    func instantiate(
        module: any WebAssemblyCompiledModule,
        imports: [WasmImportBinding],
        hostCallHandler: WasmHostCallHandler?
    ) -> Result<[WasmInstantiatedExport], WasmEngineError>
    func callFunction(
        funcId: UInt64,
        args: [WasmValue],
        resultCount: Int
    ) -> Result<[WasmValue], WasmEngineError>
    func functionSignature(funcId: UInt64) -> WasmFuncSignature?
    func createMemory(initialPages: UInt32, maxPages: UInt32?, shared: Bool) -> Result<UInt64, WasmEngineError>
    func memoryView(memId: UInt64) -> Result<WasmMemoryView, WasmEngineError>
    func growMemory(memId: UInt64, deltaPages: UInt32) -> Result<Int32, WasmEngineError>
    func createTable(
        elementKind: WasmValueKind,
        initialLength: UInt32,
        maxLength: UInt32?,
        initialValue: WasmValue
    ) -> Result<UInt64, WasmEngineError>
    func tableSize(tableId: UInt64) -> Result<UInt32, WasmEngineError>
    func tableGet(tableId: UInt64, index: UInt32) -> Result<WasmValue, WasmEngineError>
    func tableSet(tableId: UInt64, index: UInt32, value: WasmValue) -> Result<Void, WasmEngineError>
    func tableGrow(tableId: UInt64, delta: UInt32, initialValue: WasmValue) -> Result<Int32, WasmEngineError>
    func createGlobal(initialValue: WasmValue, mutable: Bool) -> Result<UInt64, WasmEngineError>
    func globalGet(globalId: UInt64) -> Result<WasmValue, WasmEngineError>
    func globalSet(globalId: UInt64, value: WasmValue) -> Result<Void, WasmEngineError>
    func drainDroppedExternRefs() -> [UInt64]
    func dispose()
}

/// Protocol abstracting the native non-JIT WebAssembly engine (`wasmi 2.0.6`).
public protocol WebAssemblyEngineProviding: Sendable {
    var isAvailable: Bool { get }
    func validate(_ bytes: Data) -> Result<Void, WasmEngineError>
    func makeStoreSession(options: WasmStoreOptions) -> Result<any WebAssemblyStoreSession, WasmEngineError>
}

public extension WebAssemblyEngineProviding {
    var isAvailable: Bool { true }
}

/// Safe fallback used in Lite/extension targets and tests that do not supply a WebAssembly engine.
public struct NoOpWebAssemblyEngine: WebAssemblyEngineProviding {
    public static let unavailableMessage =
        "Native WebAssembly engine (VibeArborRuntimeFull) is unavailable in this target."

    public var isAvailable: Bool { false }

    public init() {}

    public func validate(_ bytes: Data) -> Result<Void, WasmEngineError> {
        _ = bytes
        return .failure(WasmEngineError(status: .runtime, message: Self.unavailableMessage))
    }

    public func makeStoreSession(options: WasmStoreOptions) -> Result<any WebAssemblyStoreSession, WasmEngineError> {
        _ = options
        return .failure(WasmEngineError(status: .runtime, message: Self.unavailableMessage))
    }
}
