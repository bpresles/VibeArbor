import Foundation
import VibeArborCore
#if VIBEARBOR_RUNTIME_FULL
import VibeArborBiomeFFI

/// Native Biome v2.6.12 FFI adapter backed by `VibeArborBiome.xcframework` (linked exclusively in `VibeArborApp`).
struct RustBiomeFFIAdapter: BiomeEngineProviding, Sendable {
    var isAvailable: Bool { true }

    var version: String {
        String(cString: vibearbor_biome_version())
    }

    func checkFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?,
        applyFixes: Bool,
        unsafeFixes: Bool
    ) -> BiomeCheckFileResult {
        let rawPtr: UnsafeMutablePointer<CChar>? = source.withCString { srcPtr in
            filePath.withCString { pathPtr in
                Self.withOptionalCString(configJSONOrPath) { cfgPtr in
                    vibearbor_biome_check_file(
                        srcPtr,
                        pathPtr,
                        cfgPtr,
                        applyFixes ? 1 : 0,
                        unsafeFixes ? 1 : 0
                    )
                }
            }
        }
        defer {
            vibearbor_biome_string_free(rawPtr)
        }

        guard let rawPtr,
              let data = String(cString: rawPtr).data(using: .utf8),
              let decoded = try? JSONDecoder().decode(BiomeCheckFileResult.self, from: data)
        else {
            return BiomeCheckFileResult(
                formattedCode: source,
                changed: false,
                diagnostics: [],
                fixedCount: 0,
                error: "Failed to decode vibearbor_biome_check_file response."
            )
        }
        return decoded
    }

    func formatFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult {
        let rawPtr: UnsafeMutablePointer<CChar>? = source.withCString { srcPtr in
            filePath.withCString { pathPtr in
                Self.withOptionalCString(configJSONOrPath) { cfgPtr in
                    vibearbor_biome_format_file(srcPtr, pathPtr, cfgPtr)
                }
            }
        }
        defer {
            vibearbor_biome_string_free(rawPtr)
        }

        guard let rawPtr,
              let data = String(cString: rawPtr).data(using: .utf8),
              let decoded = try? JSONDecoder().decode(BiomeTransformFileResult.self, from: data)
        else {
            return BiomeTransformFileResult(
                formattedCode: source,
                changed: false,
                error: "Failed to decode vibearbor_biome_format_file response."
            )
        }
        return decoded
    }

    func organizeImports(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult {
        let rawPtr: UnsafeMutablePointer<CChar>? = source.withCString { srcPtr in
            filePath.withCString { pathPtr in
                Self.withOptionalCString(configJSONOrPath) { cfgPtr in
                    vibearbor_biome_organize_imports(srcPtr, pathPtr, cfgPtr)
                }
            }
        }
        defer {
            vibearbor_biome_string_free(rawPtr)
        }

        guard let rawPtr,
              let data = String(cString: rawPtr).data(using: .utf8),
              let decoded = try? JSONDecoder().decode(BiomeTransformFileResult.self, from: data)
        else {
            return BiomeTransformFileResult(
                formattedCode: source,
                changed: false,
                error: "Failed to decode vibearbor_biome_organize_imports response."
            )
        }
        return decoded
    }

    func checkProject(
        rootDir: String,
        options: BiomeCheckProjectOptions
    ) -> BiomeCheckProjectResult {
        guard let optData = try? JSONEncoder().encode(options),
              let optJSON = String(data: optData, encoding: .utf8)
        else {
            return BiomeCheckProjectResult(error: "Failed to encode BiomeCheckProjectOptions.")
        }

        let rawPtr: UnsafeMutablePointer<CChar>? = rootDir.withCString { rootPtr in
            optJSON.withCString { optPtr in
                vibearbor_biome_check_project(rootPtr, optPtr)
            }
        }
        defer {
            vibearbor_biome_string_free(rawPtr)
        }

        guard let rawPtr,
              let data = String(cString: rawPtr).data(using: .utf8),
              let decoded = try? JSONDecoder().decode(BiomeCheckProjectResult.self, from: data)
        else {
            return BiomeCheckProjectResult(error: "Failed to decode vibearbor_biome_check_project response.")
        }
        return decoded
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
#endif
