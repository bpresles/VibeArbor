import Darwin
import Foundation
import VibeArborContracts
import VibeArborCore
#if VIBEARBOR_RUNTIME_FULL
import VibeArborRuntimeFullFFI
#else
import VibeArborRuntimeLiteFFI
#endif

/// In-process Rust (`oxc`, `oxc_resolver`, `tar`/`flate2`, Tailwind scanner, Vite/Bun dev server, and full-only Rolldown) FFI adapter for `BunRuntimeWorker` and `VibeArborApp`.
struct RustRuntimeFFIAdapter: JSModuleCompiling, ProductionBundling, TailwindCandidateScanning, PackageArchiveExtracting, Sendable {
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
