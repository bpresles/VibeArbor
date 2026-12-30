import Darwin
import Foundation
import VibeArborContracts
import VibeArborCore
#if VIBEARBOR_RUNTIME_FULL
import VibeArborRuntimeFullFFI
#else
import VibeArborRuntimeLiteFFI
#endif

/// In-process Rust (`oxc`, `oxc_resolver`, `tar`/`flate2`, Tailwind scanner, Vite/Bun dev server, and full-only Rolldown / wasmi) FFI adapter for `BunRuntimeWorker` and `VibeArborApp`.
struct RustRuntimeFFIAdapter: JSModuleCompiling, ProductionBundling, TailwindCandidateScanning, PackageArchiveExtracting, WebAssemblyEngineProviding, Sendable {
    func transform(
        source: String,
        filename: String,
        mode: JSTransformMode,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        // Note: `vibearbor_runtime_transform_module` currently uses automatic JSX transform in `oxc_engine`.
        _ = jsxRuntime

        let raw: VibeArborTransformResult = source.withCString { srcPtr in
            filename.withCString { filePtr in
                mode.rawValue.withCString { modePtr in
                    Self.withOptionalCString(defineJSON) { defPtr in
                        vibearbor_runtime_transform_module(srcPtr, filePtr, modePtr, defPtr)
                    }
                }
            }
        }
        defer {
            vibearbor_transform_result_free(raw)
        }

        let code = raw.code_utf8.map { String(cString: $0) } ?? ""
        let sourceMap = raw.map_utf8.map { String(cString: $0) }
        let exportsJSON = raw.exports_json.map { String(cString: $0) }
        let error = raw.error_utf8.map { String(cString: $0) }

        return JSTransformOutput(
            exitCode: raw.exit_code,
            code: code,
            sourceMap: sourceMap,
            error: error,
            exportsJSON: exportsJSON
        )
    }

    func transformModuleEx(
        source: String,
        filename: String,
        mode: JSTransformMode,
        hoistMocks: Bool,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        #if VIBEARBOR_RUNTIME_FULL
        let modeString = (hoistMocks && mode == .workerCJS) ? "test_worker_cjs" : mode.rawValue
        let optionsJSON = Self.encodeTransformExOptions(
            hoistMocks: hoistMocks,
            jsxRuntime: jsxRuntime,
            defineJSON: defineJSON
        )
        let raw: VibeArborTransformResult = source.withCString { srcPtr in
            filename.withCString { filePtr in
                modeString.withCString { modePtr in
                    Self.withOptionalCString(optionsJSON) { optPtr in
                        vibearbor_runtime_transform_module_ex(srcPtr, filePtr, modePtr, optPtr)
                    }
                }
            }
        }
        defer {
            vibearbor_transform_result_free(raw)
        }

        return JSTransformOutput(
            exitCode: raw.exit_code,
            code: raw.code_utf8.map { String(cString: $0) } ?? "",
            sourceMap: raw.map_utf8.map { String(cString: $0) },
            error: raw.error_utf8.map { String(cString: $0) },
            exportsJSON: raw.exports_json.map { String(cString: $0) }
        )
        #else
        if hoistMocks {
            switch mode {
            case .workerCJS:
                return TestMockHoister.hoistAndTransformToWorkerCJS(source: source, filename: filename)
            case .browserESM:
                return TestMockHoister.hoistESMOnly(source: source)
            case .check, .svgr:
                break
            }
        }
        return transform(
            source: source,
            filename: filename,
            mode: mode,
            jsxRuntime: jsxRuntime,
            defineJSON: defineJSON
        )
        #endif
    }

    func resolve(
        specifier: String,
        fromFile: String,
        options: JSResolveOptions
    ) -> String? {
        let optionsJSON = Self.encodeResolveOptions(options)
        let rawPtr: UnsafeMutablePointer<CChar>? = specifier.withCString { specPtr in
            fromFile.withCString { importerPtr in
                Self.withOptionalCString(optionsJSON) { optPtr in
                    vibearbor_runtime_resolve_specifier(specPtr, importerPtr, optPtr)
                }
            }
        }
        defer {
            vibearbor_runtime_string_free(rawPtr)
        }

        guard let rawPtr else {
            return nil
        }
        let jsonString = String(cString: rawPtr)
        guard let data = jsonString.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(FFIResolveResponse.self, from: data),
              let resolved = decoded.resolved,
              !resolved.isEmpty
        else {
            return nil
        }
        return resolved
    }

    func prebundleDeps(options: PrebundleOptions) -> PrebundleReport {
        prebundleDeps(options: options, workspaceRoots: [], tsconfigPath: nil, force: nil)
    }

    func prebundleDeps(
        options: PrebundleOptions,
        workspaceRoots: [String],
        tsconfigPath: String?,
        force: Bool? = nil
    ) -> PrebundleReport {
        let optionsJSON = Self.encodePrebundleOptions(
            options,
            workspaceRoots: workspaceRoots,
            tsconfigPath: tsconfigPath,
            force: force
        )
        var reportPtr: UnsafeMutablePointer<CChar>?
        let exitCode: Int32 = options.projectRoot.withCString { rootPtr in
            options.outDir.withCString { outPtr in
                Self.withOptionalCString(optionsJSON) { optPtr in
                    vibearbor_runtime_prebundle_deps(rootPtr, outPtr, optPtr, &reportPtr)
                }
            }
        }
        defer {
            vibearbor_runtime_string_free(reportPtr)
        }

        if let reportPtr {
            let reportString = String(cString: reportPtr)
            if let data = reportString.data(using: .utf8),
               let report = try? JSONDecoder().decode(FFIPrebundleReport.self, from: data)
            {
                var bundledFiles = (report.optimized?.values.map(\.file) ?? []).sorted()
                if let sharedFile = report.sharedFile,
                   !sharedFile.isEmpty,
                   !bundledFiles.contains(sharedFile)
                {
                    bundledFiles.append(sharedFile)
                }
                let errorMessage: String? = {
                    if let err = report.error, !err.isEmpty {
                        return err
                    }
                    if exitCode != 0 {
                        return "vibearbor_runtime_prebundle_deps failed with code \(exitCode)"
                    }
                    return nil
                }()
                return PrebundleReport(
                    exitCode: exitCode,
                    bundledFiles: bundledFiles,
                    depHash: report.hash,
                    metadataJSON: reportString,
                    warnings: report.warnings ?? [],
                    error: errorMessage
                )
            }
            if exitCode != 0 {
                return PrebundleReport(
                    exitCode: exitCode,
                    error: reportString
                )
            }
        }

        return PrebundleReport(
            exitCode: exitCode,
            error: exitCode == 0 ? nil : "vibearbor_runtime_prebundle_deps failed with code \(exitCode)"
        )
    }

    func startDevServer(
        configJSON: String,
        dynamicCallback: VibeArborDynamicRequestCallback?,
        contextPointer: UnsafeMutableRawPointer?
    ) -> (boundPort: UInt16, error: String?) {
        var boundPort: UInt16 = 0
        var errorPtr: UnsafeMutablePointer<CChar>?
        let freeCallback: VibeArborMemoryFreeFn? = dynamicCallback != nil ? { ptr in
            Darwin.free(ptr)
        } : nil

        let rc: Int32 = configJSON.withCString { cfgPtr in
            vibearbor_runtime_start_dev_server(
                cfgPtr,
                dynamicCallback,
                freeCallback,
                contextPointer,
                &boundPort,
                &errorPtr
            )
        }
        defer {
            vibearbor_runtime_string_free(errorPtr)
        }

        if rc == 0 && boundPort > 0 {
            return (boundPort, nil)
        }
        let message = errorPtr.map { String(cString: $0) }
            ?? "vibearbor_runtime_start_dev_server failed with code \(rc)"
        return (0, message)
    }

    func stopHTTPServer() {
        vibearbor_runtime_stop_http_server()
    }

    func stopHTTPServer(onPort port: UInt16) {
        vibearbor_runtime_stop_http_server_on_port(port)
    }

    func hmrBroadcast(jsonPayload: String) {
        jsonPayload.withCString { ptr in
            vibearbor_runtime_hmr_broadcast(ptr)
        }
    }

    func hmrBroadcast(onPort port: UInt16, jsonPayload: String) {
        jsonPayload.withCString { ptr in
            vibearbor_runtime_hmr_broadcast_on_port(port, ptr)
        }
    }

    func hmrClientCount() -> Int {
        Int(vibearbor_runtime_hmr_client_count())
    }

    func hmrClientCount(onPort port: UInt16) -> Int {
        Int(vibearbor_runtime_hmr_client_count_on_port(port))
    }

    func notifyFilesChanged(paths: [String]) {
        guard !paths.isEmpty,
              let data = try? JSONEncoder().encode(paths),
              let json = String(data: data, encoding: .utf8)
        else {
            return
        }
        json.withCString { ptr in
            vibearbor_runtime_notify_files_changed(ptr)
        }
    }

    func notifyFilesChanged(onPort port: UInt16, paths: [String]) {
        guard !paths.isEmpty,
              let data = try? JSONEncoder().encode(paths),
              let json = String(data: data, encoding: .utf8)
        else {
            return
        }
        json.withCString { ptr in
            vibearbor_runtime_notify_files_changed_on_port(port, ptr)
        }
    }

    func setWatcherPaused(_ paused: Bool) {
        vibearbor_runtime_set_watcher_paused(paused ? 1 : 0)
    }

    func scanCandidates(rootPath: String, changedPaths: [String]) -> [String] {
        let changedPathsJSON: String?
        if changedPaths.isEmpty {
            changedPathsJSON = nil
        } else if let encoded = try? JSONEncoder().encode(changedPaths),
                  let str = String(data: encoded, encoding: .utf8)
        {
            changedPathsJSON = str
        } else {
            changedPathsJSON = nil
        }

        let rawPtr: UnsafeMutablePointer<CChar>? = rootPath.withCString { rootPtr in
            Self.withOptionalCString(changedPathsJSON) { changedPtr in
                vibearbor_runtime_scan_tailwind_candidates(rootPtr, changedPtr)
            }
        }
        defer {
            vibearbor_runtime_string_free(rawPtr)
        }

        guard let rawPtr else {
            return []
        }
        let jsonString = String(cString: rawPtr)
        guard let data = jsonString.data(using: .utf8),
              let candidates = try? JSONDecoder().decode([String].self, from: data)
        else {
            return []
        }
        return candidates
    }

    func extractNpmTarball(tgzPath: String, destDir: String, isOptional: Bool) -> ArchiveExtractResult {
        var reportPtr: UnsafeMutablePointer<CChar>?
        let exitCode = tgzPath.withCString { tgzPtr in
            destDir.withCString { destPtr in
                vibearbor_runtime_extract_npm_tgz(
                    tgzPtr,
                    destPtr,
                    isOptional ? 1 : 0,
                    &reportPtr
                )
            }
        }
        defer {
            vibearbor_runtime_string_free(reportPtr)
        }

        if let reportPtr {
            let reportString = String(cString: reportPtr)
            if let data = reportString.data(using: .utf8),
               let report = try? JSONDecoder().decode(FFIExtractReport.self, from: data)
            {
                let rawStatus = report.status ?? Self.fallbackStatus(exitCode: exitCode)
                let normalizedStatus = rawStatus == "blocked_native" ? "blocked" : rawStatus
                return ArchiveExtractResult(
                    status: normalizedStatus,
                    reason: report.reason,
                    blockedFiles: report.blockedFiles ?? [],
                    wasmFiles: report.wasmFiles ?? [],
                    extractedFileCount: report.extractedFiles ?? report.extractedFileCount ?? 0,
                    extractedBytes: report.totalBytes ?? report.extractedBytes ?? 0
                )
            }
        }

        return ArchiveExtractResult(
            status: Self.fallbackStatus(exitCode: exitCode),
            reason: exitCode == 0 ? nil : "vibearbor_runtime_extract_npm_tgz failed with code \(exitCode)"
        )
    }

    static func evictCaches() {
        vibearbor_runtime_evict_caches()
    }

    // MARK: - WebAssemblyEngineProviding (M21, VibeArborRuntimeFull only)

    var isAvailable: Bool {
        #if VIBEARBOR_RUNTIME_FULL
        return true
        #else
        return false
        #endif
    }

    func validate(_ bytes: Data) -> Result<Void, WasmEngineError> {
        #if VIBEARBOR_RUNTIME_FULL
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc: Int32 = bytes.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return vibearbor_wasm_validate(ptr, bytes.count, &errPtr)
        }
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc == 0 {
            return .success(())
        }
        let status = WasmStatus(rawValue: rc) ?? .compile
        let msg = errPtr.map { String(cString: $0) } ?? "Invalid WebAssembly module"
        return .failure(WasmEngineError(status: status, message: msg))
        #else
        _ = bytes
        return .failure(WasmEngineError(status: .runtime, message: NoOpWebAssemblyEngine.unavailableMessage))
        #endif
    }

    func makeStoreSession(options: WasmStoreOptions) -> Result<any WebAssemblyStoreSession, WasmEngineError> {
        #if VIBEARBOR_RUNTIME_FULL
        let optionsJSON: String? = (try? JSONEncoder().encode(options)).flatMap { String(data: $0, encoding: .utf8) }
        var errPtr: UnsafeMutablePointer<CChar>?
        let storePtr: OpaquePointer? = Self.withOptionalCString(optionsJSON) { optPtr in
            vibearbor_wasm_store_new(optPtr, &errPtr)
        }
        defer { vibearbor_runtime_string_free(errPtr) }
        guard let storePtr else {
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to create WebAssembly store"
            return .failure(WasmEngineError(status: .runtime, message: msg))
        }
        return .success(RustWasmStoreSession(storePtr: storePtr))
        #else
        _ = options
        return .failure(WasmEngineError(status: .runtime, message: NoOpWebAssemblyEngine.unavailableMessage))
        #endif
    }

    // MARK: - ProductionBundling (M18, VibeArborRuntimeFull only)

    func buildBundle(
        config: ProductionBuildConfig,
        pluginHandler: (@Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?)?
    ) -> ProductionBuildReport {
        #if VIBEARBOR_RUNTIME_FULL
        guard let configData = try? JSONEncoder().encode(config),
              let configJSON = String(data: configData, encoding: .utf8)
        else {
            return ProductionBuildReport(exitCode: 1, error: "Failed to encode ProductionBuildConfig.")
        }

        let retainedBox: Unmanaged<BundlerPluginCallbackBox>?
        let pluginCallback: VibeArborBundlerPluginCallback?
        let freeCallback: VibeArborMemoryFreeFn?
        let contextPtr: UnsafeMutableRawPointer?

        if let pluginHandler {
            let box = BundlerPluginCallbackBox(handler: pluginHandler)
            let retained = Unmanaged.passRetained(box)
            retainedBox = retained
            contextPtr = retained.toOpaque()
            pluginCallback = { ctx, eventPtr in
                guard let ctx else { return nil }
                let box = Unmanaged<BundlerPluginCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                let eventJSON = String(cString: eventPtr)
                guard let data = eventJSON.data(using: .utf8),
                      let event = try? JSONDecoder().decode(ProductionBundlerHookEvent.self, from: data),
                      let response = box.handler(event),
                      let respData = try? JSONEncoder().encode(response),
                      let respStr = String(data: respData, encoding: .utf8)
                else {
                    return nil
                }
                return strdup(respStr)
            }
            freeCallback = { ptr in
                Darwin.free(ptr)
            }
        } else {
            retainedBox = nil
            contextPtr = nil
            pluginCallback = nil
            freeCallback = nil
        }

        defer {
            retainedBox?.release()
        }

        var reportPtr: UnsafeMutablePointer<CChar>?
        let exitCode: Int32 = configJSON.withCString { cfgPtr in
            vibearbor_runtime_build_bundle(
                cfgPtr,
                pluginCallback ?? nil,
                freeCallback ?? nil,
                contextPtr,
                &reportPtr
            )
        }
        defer {
            vibearbor_runtime_string_free(reportPtr)
        }

        if let reportPtr {
            let reportString = String(cString: reportPtr)
            if let data = reportString.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(ProductionBuildReport.self, from: data)
            {
                return decoded
            }
            return ProductionBuildReport(exitCode: exitCode == 0 ? 1 : exitCode, error: reportString)
        }

        return ProductionBuildReport(
            exitCode: exitCode == 0 ? 1 : exitCode,
            error: "vibearbor_runtime_build_bundle returned no report."
        )
        #else
        _ = config
        _ = pluginHandler
        return ProductionBuildReport(
            exitCode: 1,
            error: "Production bundling is unavailable in BunRuntimeWorker (lite FFI); run from VibeArborApp host runtime."
        )
        #endif
    }

    func minifyModule(
        source: String,
        filename: String,
        optionsJSON: String
    ) -> JSTransformOutput {
        #if VIBEARBOR_RUNTIME_FULL
        let raw: VibeArborTransformResult = source.withCString { srcPtr in
            filename.withCString { filePtr in
                optionsJSON.withCString { optPtr in
                    vibearbor_runtime_minify_module(srcPtr, filePtr, optPtr)
                }
            }
        }
        defer {
            vibearbor_transform_result_free(raw)
        }

        let code = raw.code_utf8.map { String(cString: $0) } ?? ""
        let sourceMap = raw.map_utf8.map { String(cString: $0) }
        let exportsJSON = raw.exports_json.map { String(cString: $0) }
        let error = raw.error_utf8.map { String(cString: $0) }

        return JSTransformOutput(
            exitCode: raw.exit_code,
            code: code,
            sourceMap: sourceMap,
            error: error,
            exportsJSON: exportsJSON
        )
        #else
        _ = source
        _ = filename
        _ = optionsJSON
        return JSTransformOutput(
            exitCode: 1,
            code: "",
            error: "Module minification is unavailable in BunRuntimeWorker (lite FFI)."
        )
        #endif
    }

    // MARK: - Helpers

    private static func fallbackStatus(exitCode: Int32) -> String {
        switch exitCode {
        case 0:
            return "ok"
        case 2:
            return "blocked"
        default:
            return "error"
        }
    }

    /// Only serializes non-empty fields so Rust's `ResolverOptionsJson` preserves its built-in defaults
    /// when `JSResolveOptions` leaves arrays empty, and maps `aliases` -> `"alias"`.
    private static func encodeResolveOptions(_ options: JSResolveOptions) -> String? {
        var payload: [String: Any] = [:]
        if !options.conditions.isEmpty {
            payload["conditions"] = options.conditions
        }
        if !options.mainFields.isEmpty {
            payload["mainFields"] = options.mainFields
        }
        if !options.extensions.isEmpty {
            payload["extensions"] = options.extensions
        }
        if let tsconfigPath = options.tsconfigPath, !tsconfigPath.isEmpty {
            payload["tsconfigPath"] = tsconfigPath
        }
        if !options.aliases.isEmpty {
            payload["alias"] = options.aliases
        }
        guard !payload.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return json
    }

    #if VIBEARBOR_RUNTIME_FULL
    private static func encodeTransformExOptions(
        hoistMocks: Bool,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> String? {
        var payload: [String: Any] = ["hoistMocks": hoistMocks]
        if let jsxRuntime, !jsxRuntime.isEmpty {
            payload["jsxRuntime"] = jsxRuntime
        }
        if let defineJSON,
           let data = defineJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           !parsed.isEmpty
        {
            payload["defines"] = parsed
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return json
    }
    #endif

    private static func encodePrebundleOptions(
        _ options: PrebundleOptions,
        workspaceRoots: [String],
        tsconfigPath: String?,
        force: Bool?
    ) -> String? {
        var payload: [String: Any] = [:]
        if !options.entryPoints.isEmpty {
            payload["entries"] = options.entryPoints
        }
        if !options.external.isEmpty {
            payload["exclude"] = options.external
        }
        if !options.defines.isEmpty {
            payload["defines"] = options.defines
        }
        if !workspaceRoots.isEmpty {
            payload["workspaceRoots"] = workspaceRoots
        }
        if let tsconfigPath, !tsconfigPath.isEmpty {
            payload["tsconfigPath"] = tsconfigPath
        }
        if let force {
            payload["force"] = force
        }
        guard !payload.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return json
    }

    private static func withOptionalCString<R>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> R
    ) -> R {
        if let value {
            return value.withCString { ptr in
                body(ptr)
            }
        }
        return body(nil)
    }
}

private struct FFIResolveResponse: Decodable {
    let resolved: String?
    let error: String?
}

private struct FFIPrebundleOptimizedInfo: Decodable {
    let file: String
    let needsInterop: Bool?
}

private struct FFIPrebundleReport: Decodable {
    let status: String?
    let cached: Bool?
    let hash: String?
    let sharedFile: String?
    let optimized: [String: FFIPrebundleOptimizedInfo]?
    let warnings: [String]?
    let error: String?
}

private struct FFIExtractReport: Decodable {
    let status: String?
    let reason: String?
    let blockedFiles: [String]?
    let wasmFiles: [String]?
    let extractedFiles: Int?
    let totalBytes: UInt64?
    let extractedFileCount: Int?
    let extractedBytes: UInt64?
}

private final class BundlerPluginCallbackBox: @unchecked Sendable {
    let handler: @Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?

    init(handler: @escaping @Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?) {
        self.handler = handler
    }
}

#if VIBEARBOR_RUNTIME_FULL
private final class WasmHostCallBox: @unchecked Sendable {
    let handler: WasmHostCallHandler?

    init(handler: WasmHostCallHandler?) {
        self.handler = handler
    }
}

private final class RustWasmCompiledModule: WebAssemblyCompiledModule, @unchecked Sendable {
    private var modulePtr: OpaquePointer?

    init(modulePtr: OpaquePointer) {
        self.modulePtr = modulePtr
    }

    deinit {
        if let ptr = modulePtr {
            vibearbor_wasm_module_free(ptr)
            modulePtr = nil
        }
    }

    var rawPointer: OpaquePointer? { modulePtr }

    func imports() -> [WasmImportDescriptor] {
        guard let ptr = modulePtr,
              let jsonPtr = vibearbor_wasm_module_imports_json(ptr)
        else { return [] }
        defer { vibearbor_runtime_string_free(jsonPtr) }
        let json = String(cString: jsonPtr)
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([WasmImportDescriptor].self, from: data)
        else { return [] }
        return decoded
    }

    func exports() -> [WasmExportDescriptor] {
        guard let ptr = modulePtr,
              let jsonPtr = vibearbor_wasm_module_exports_json(ptr)
        else { return [] }
        defer { vibearbor_runtime_string_free(jsonPtr) }
        let json = String(cString: jsonPtr)
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([WasmExportDescriptor].self, from: data)
        else { return [] }
        return decoded
    }

    func customSections(named name: String) -> [Data] {
        guard let ptr = modulePtr else { return [] }
        let jsonPtr: UnsafeMutablePointer<CChar>? = name.withCString { namePtr in
            vibearbor_wasm_module_custom_sections_json(ptr, namePtr)
        }
        guard let jsonPtr else { return [] }
        defer { vibearbor_runtime_string_free(jsonPtr) }
        let json = String(cString: jsonPtr)
        guard let data = json.data(using: .utf8),
              let b64Strings = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return b64Strings.compactMap { Data(base64Encoded: $0) }
    }
}

private final class RustWasmStoreSession: WebAssemblyStoreSession, @unchecked Sendable {
    private var storePtr: OpaquePointer?
    private var retainedHostBoxes: [Unmanaged<WasmHostCallBox>] = []

    init(storePtr: OpaquePointer) {
        self.storePtr = storePtr
    }

    deinit {
        dispose()
    }

    func dispose() {
        if let ptr = storePtr {
            vibearbor_wasm_store_free(ptr)
            storePtr = nil
        }
        for box in retainedHostBoxes {
            box.release()
        }
        retainedHostBoxes.removeAll()
    }

    func compileModule(_ bytes: Data) -> Result<any WebAssemblyCompiledModule, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var errPtr: UnsafeMutablePointer<CChar>?
        let modPtr: OpaquePointer? = bytes.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return vibearbor_wasm_module_compile(storePtr, ptr, bytes.count, &errPtr)
        }
        defer { vibearbor_runtime_string_free(errPtr) }
        guard let modPtr else {
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to compile WebAssembly module"
            return .failure(WasmEngineError(status: .compile, message: msg))
        }
        return .success(RustWasmCompiledModule(modulePtr: modPtr))
    }

    func instantiate(
        module: any WebAssemblyCompiledModule,
        imports: [WasmImportBinding],
        hostCallHandler: WasmHostCallHandler?
    ) -> Result<[WasmInstantiatedExport], WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        guard let rustMod = module as? RustWasmCompiledModule, let modPtr = rustMod.rawPointer else {
            return .failure(WasmEngineError(status: .runtime, message: "Invalid WebAssembly module handle"))
        }
        let manifestJSON: String? = (try? JSONEncoder().encode(imports)).flatMap { String(data: $0, encoding: .utf8) }

        let cbCtx: UnsafeMutableRawPointer?
        let hostCallCb: VibeArborWasmHostCallFn?
        let freeCb: VibeArborMemoryFreeFn?
        if let hostCallHandler {
            let box = WasmHostCallBox(handler: hostCallHandler)
            let retained = Unmanaged.passRetained(box)
            retainedHostBoxes.append(retained)
            cbCtx = retained.toOpaque()
            hostCallCb = { ctx, importId, argsPtr, argsLen, outResultsPtr, resultsCap, outErrPtr in
                guard let ctx else { return Int32(VIBEARBOR_WASM_ERR_RUNTIME.rawValue) }
                let box = Unmanaged<WasmHostCallBox>.fromOpaque(ctx).takeUnretainedValue()
                guard let handler = box.handler else { return Int32(VIBEARBOR_WASM_ERR_RUNTIME.rawValue) }
                var args: [WasmValue] = []
                if argsLen > 0, let argsPtr {
                    args.reserveCapacity(argsLen)
                    for i in 0..<argsLen {
                        args.append(RustWasmStoreSession.fromC(argsPtr[i]))
                    }
                }
                switch handler(importId, args) {
                case let .success(results):
                    let count = min(results.count, resultsCap)
                    if count > 0, let outResultsPtr {
                        for i in 0..<count {
                            outResultsPtr[i] = RustWasmStoreSession.toC(results[i])
                        }
                    }
                    return Int32(VIBEARBOR_WASM_OK.rawValue)
                case let .failure(err):
                    if let outErrPtr {
                        outErrPtr.pointee = strdup(err.message)
                    }
                    return err.status.rawValue
                }
            }
            freeCb = { ptr in
                Darwin.free(ptr)
            }
        } else {
            cbCtx = nil
            hostCallCb = nil
            freeCb = nil
        }

        var exportsPtr: UnsafeMutablePointer<CChar>?
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc: Int32 = {
            if let manifestJSON {
                return manifestJSON.withCString { mPtr in
                    vibearbor_wasm_instantiate(
                        storePtr,
                        modPtr,
                        mPtr,
                        hostCallCb ?? nil,
                        freeCb ?? nil,
                        cbCtx,
                        &exportsPtr,
                        &errPtr
                    )
                }
            }
            return vibearbor_wasm_instantiate(
                storePtr,
                modPtr,
                nil,
                hostCallCb ?? nil,
                freeCb ?? nil,
                cbCtx,
                &exportsPtr,
                &errPtr
            )
        }()
        defer {
            vibearbor_runtime_string_free(exportsPtr)
            vibearbor_runtime_string_free(errPtr)
        }

        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .link
            let msg = errPtr.map { String(cString: $0) } ?? "WebAssembly instantiation failed"
            return .failure(WasmEngineError(status: status, message: msg))
        }

        guard let exportsPtr,
              let data = String(cString: exportsPtr).data(using: .utf8),
              let decoded = try? JSONDecoder().decode([WasmInstantiatedExport].self, from: data)
        else {
            return .success([])
        }
        return .success(decoded)
    }

    func callFunction(
        funcId: UInt64,
        args: [WasmValue],
        resultCount: Int
    ) -> Result<[WasmValue], WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        let cArgs = args.map(Self.toC)
        var cResults = [VibeArborWasmVal](repeating: VibeArborWasmVal(), count: max(1, resultCount))
        var outLen: Int = 0
        var errPtr: UnsafeMutablePointer<CChar>?

        let rc: Int32 = cArgs.withUnsafeBufferPointer { argsBuf in
            cResults.withUnsafeMutableBufferPointer { resBuf in
                vibearbor_wasm_func_call(
                    storePtr,
                    funcId,
                    argsBuf.baseAddress,
                    argsBuf.count,
                    resBuf.baseAddress,
                    resultCount,
                    &outLen,
                    &errPtr
                )
            }
        }
        defer { vibearbor_runtime_string_free(errPtr) }

        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .runtime
            let msg = errPtr.map { String(cString: $0) } ?? "WebAssembly function call failed"
            return .failure(WasmEngineError(status: status, message: msg))
        }

        var out: [WasmValue] = []
        out.reserveCapacity(outLen)
        for i in 0..<outLen {
            out.append(Self.fromC(cResults[i]))
        }
        return .success(out)
    }

    func functionSignature(funcId: UInt64) -> WasmFuncSignature? {
        guard let storePtr,
              let jsonPtr = vibearbor_wasm_func_type_json(storePtr, funcId)
        else { return nil }
        defer { vibearbor_runtime_string_free(jsonPtr) }
        guard let data = String(cString: jsonPtr).data(using: .utf8),
              let sig = try? JSONDecoder().decode(WasmFuncSignature.self, from: data)
        else { return nil }
        return sig
    }

    func createMemory(initialPages: UInt32, maxPages: UInt32?, shared: Bool) -> Result<UInt64, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var memId: UInt64 = 0
        var errPtr: UnsafeMutablePointer<CChar>?
        let maxC: Int64 = maxPages.map(Int64.init) ?? -1
        let rc = vibearbor_wasm_memory_new(storePtr, initialPages, maxC, shared ? 1 : 0, &memId, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to create WebAssembly.Memory"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(memId)
    }

    func memoryView(memId: UInt64) -> Result<WasmMemoryView, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var view = VibeArborWasmMemoryView()
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_memory_view(storePtr, memId, &view, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to read WebAssembly.Memory"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(WasmMemoryView(
            data: view.data,
            byteLength: view.byte_len,
            currentPages: view.current_pages,
            maxPages: view.max_pages,
            generation: view.generation
        ))
    }

    func growMemory(memId: UInt64, deltaPages: UInt32) -> Result<Int32, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var prev: Int32 = -1
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_memory_grow(storePtr, memId, deltaPages, &prev, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to grow WebAssembly.Memory"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(prev)
    }

    func createTable(
        elementKind: WasmValueKind,
        initialLength: UInt32,
        maxLength: UInt32?,
        initialValue: WasmValue
    ) -> Result<UInt64, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var tableId: UInt64 = 0
        var errPtr: UnsafeMutablePointer<CChar>?
        let maxC: Int64 = maxLength.map(Int64.init) ?? -1
        let rc = vibearbor_wasm_table_new(
            storePtr,
            elementKind.rawValue,
            initialLength,
            maxC,
            Self.toC(initialValue),
            &tableId,
            &errPtr
        )
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to create WebAssembly.Table"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(tableId)
    }

    func tableSize(tableId: UInt64) -> Result<UInt32, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var sz: UInt32 = 0
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_table_size(storePtr, tableId, &sz, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to query WebAssembly.Table size"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(sz)
    }

    func tableGet(tableId: UInt64, index: UInt32) -> Result<WasmValue, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var cVal = VibeArborWasmVal()
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_table_get(storePtr, tableId, index, &cVal, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "WebAssembly.Table get out of bounds"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(Self.fromC(cVal))
    }

    func tableSet(tableId: UInt64, index: UInt32, value: WasmValue) -> Result<Void, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_table_set(storePtr, tableId, index, Self.toC(value), &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "WebAssembly.Table set failed"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(())
    }

    func tableGrow(tableId: UInt64, delta: UInt32, initialValue: WasmValue) -> Result<Int32, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var prev: Int32 = -1
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_table_grow(storePtr, tableId, delta, Self.toC(initialValue), &prev, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "WebAssembly.Table grow failed"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(prev)
    }

    func createGlobal(initialValue: WasmValue, mutable: Bool) -> Result<UInt64, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var globalId: UInt64 = 0
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_global_new(storePtr, Self.toC(initialValue), mutable ? 1 : 0, &globalId, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .type
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to create WebAssembly.Global"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(globalId)
    }

    func globalGet(globalId: UInt64) -> Result<WasmValue, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var cVal = VibeArborWasmVal()
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_global_get(storePtr, globalId, &cVal, &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .range
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to read WebAssembly.Global"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(Self.fromC(cVal))
    }

    func globalSet(globalId: UInt64, value: WasmValue) -> Result<Void, WasmEngineError> {
        guard let storePtr else {
            return .failure(WasmEngineError(status: .runtime, message: "WebAssembly store disposed"))
        }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = vibearbor_wasm_global_set(storePtr, globalId, Self.toC(value), &errPtr)
        defer { vibearbor_runtime_string_free(errPtr) }
        if rc != 0 {
            let status = WasmStatus(rawValue: rc) ?? .type
            let msg = errPtr.map { String(cString: $0) } ?? "Failed to write WebAssembly.Global"
            return .failure(WasmEngineError(status: status, message: msg))
        }
        return .success(())
    }

    func drainDroppedExternRefs() -> [UInt64] {
        guard let storePtr else { return [] }
        var collected: [UInt64] = []
        var buf = [UInt64](repeating: 0, count: 256)
        while true {
            var count: Int = 0
            let rc = buf.withUnsafeMutableBufferPointer { ptr in
                vibearbor_wasm_store_drain_dropped_externrefs(storePtr, ptr.baseAddress, ptr.count, &count)
            }
            if rc != 0 || count == 0 {
                break
            }
            collected.append(contentsOf: buf.prefix(count))
            if count < buf.count {
                break
            }
        }
        return collected
    }

    private static func toC(_ val: WasmValue) -> VibeArborWasmVal {
        var out = VibeArborWasmVal()
        switch val {
        case let .i32(v):
            out.kind = Int32(VIBEARBOR_WASM_VAL_I32.rawValue)
            out.i32_val = v
        case let .i64(v):
            out.kind = Int32(VIBEARBOR_WASM_VAL_I64.rawValue)
            out.i64_val = v
        case let .f32(v):
            out.kind = Int32(VIBEARBOR_WASM_VAL_F32.rawValue)
            out.f32_val = v
        case let .f64(v):
            out.kind = Int32(VIBEARBOR_WASM_VAL_F64.rawValue)
            out.f64_val = v
        case let .funcRef(id):
            out.kind = Int32(VIBEARBOR_WASM_VAL_FUNCREF.rawValue)
            out.ref_id = id
        case let .externRef(id):
            out.kind = Int32(VIBEARBOR_WASM_VAL_EXTERNREF.rawValue)
            out.ref_id = id
        }
        return out
    }

    private static func fromC(_ cVal: VibeArborWasmVal) -> WasmValue {
        switch cVal.kind {
        case Int32(VIBEARBOR_WASM_VAL_I32.rawValue):
            return .i32(cVal.i32_val)
        case Int32(VIBEARBOR_WASM_VAL_I64.rawValue):
            return .i64(cVal.i64_val)
        case Int32(VIBEARBOR_WASM_VAL_F32.rawValue):
            return .f32(cVal.f32_val)
        case Int32(VIBEARBOR_WASM_VAL_F64.rawValue):
            return .f64(cVal.f64_val)
        case Int32(VIBEARBOR_WASM_VAL_FUNCREF.rawValue):
            return .funcRef(cVal.ref_id)
        case Int32(VIBEARBOR_WASM_VAL_EXTERNREF.rawValue):
            return .externRef(cVal.ref_id)
        default:
            return .i32(0)
        }
    }
}
#endif
