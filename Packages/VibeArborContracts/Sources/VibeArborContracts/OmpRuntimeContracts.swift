import Foundation

/// Live runtime status snapshot reported by the bundled `oh-my-pi` WebKit runtime.
public struct OmpRuntimeStatus: Codable, Sendable, Equatable {
    public let ompVersion: String
    public let wasmLoaded: Bool
    public let wasmVersion: String
    public let wasmError: String?
    public let tuiRunning: Bool
    public let modelId: String
    public let worktreeRoot: String
    public let status: String
    public let bundleBytes: Int?
    public let statusLineReady: Bool?
    public let slashCommandCount: Int?
    public let mcpServerCount: Int?
    public let sessionId: String?

    public init(
        ompVersion: String = "19.8.15",
        wasmLoaded: Bool = false,
        wasmVersion: String = "",
        wasmError: String? = nil,
        tuiRunning: Bool = false,
        modelId: String = "unconfigured",
        worktreeRoot: String = "/workspace",
        status: String = "idle",
        bundleBytes: Int? = nil,
        statusLineReady: Bool? = nil,
        slashCommandCount: Int? = nil,
        mcpServerCount: Int? = nil,
        sessionId: String? = nil
    ) {
        self.ompVersion = ompVersion
        self.wasmLoaded = wasmLoaded
        self.wasmVersion = wasmVersion
        self.wasmError = wasmError
        self.tuiRunning = tuiRunning
        self.modelId = modelId
        self.worktreeRoot = worktreeRoot
        self.status = status
        self.bundleBytes = bundleBytes
        self.statusLineReady = statusLineReady
        self.slashCommandCount = slashCommandCount
        self.mcpServerCount = mcpServerCount
        self.sessionId = sessionId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ompVersion = try container.decodeIfPresent(String.self, forKey: .ompVersion) ?? "19.8.15"
        self.wasmLoaded = try container.decodeIfPresent(Bool.self, forKey: .wasmLoaded) ?? false
        self.wasmVersion = try container.decodeIfPresent(String.self, forKey: .wasmVersion) ?? ""
        self.wasmError = try container.decodeIfPresent(String.self, forKey: .wasmError)
        self.tuiRunning = try container.decodeIfPresent(Bool.self, forKey: .tuiRunning) ?? false
        self.modelId = try container.decodeIfPresent(String.self, forKey: .modelId) ?? "unconfigured"
        self.worktreeRoot = try container.decodeIfPresent(String.self, forKey: .worktreeRoot) ?? "/workspace"
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "idle"
        self.bundleBytes = try container.decodeIfPresent(Int.self, forKey: .bundleBytes)
        self.statusLineReady = try container.decodeIfPresent(Bool.self, forKey: .statusLineReady)
        self.slashCommandCount = try container.decodeIfPresent(Int.self, forKey: .slashCommandCount)
        self.mcpServerCount = try container.decodeIfPresent(Int.self, forKey: .mcpServerCount)
        self.sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
    }
}

/// Result returned by `OmpAgentRuntime.smokeCheck()` verifying WASM natives and ANSI TUI rendering.
public struct OmpSmokeCheckResult: Codable, Sendable, Equatable {
    public let ompVersion: String
    public let wasmLoaded: Bool
    public let wasmTarget: String
    public let visibleWidth: Int
    public let highlightLength: Int
    public let highlightHasANSI: Bool
    public let diffCount: Int
    public let tuiOutputBytes: Int
    public let tuiHasANSI: Bool
    public let tuiContainsBrand: Bool

    public init(
        ompVersion: String = "19.8.15",
        wasmLoaded: Bool = false,
        wasmTarget: String = "unloaded",
        visibleWidth: Int = 0,
        highlightLength: Int = 0,
        highlightHasANSI: Bool = false,
        diffCount: Int = 0,
        tuiOutputBytes: Int = 0,
        tuiHasANSI: Bool = false,
        tuiContainsBrand: Bool = false
    ) {
        self.ompVersion = ompVersion
        self.wasmLoaded = wasmLoaded
        self.wasmTarget = wasmTarget
        self.visibleWidth = visibleWidth
        self.highlightLength = highlightLength
        self.highlightHasANSI = highlightHasANSI
        self.diffCount = diffCount
        self.tuiOutputBytes = tuiOutputBytes
        self.tuiHasANSI = tuiHasANSI
        self.tuiContainsBrand = tuiContainsBrand
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ompVersion = try container.decodeIfPresent(String.self, forKey: .ompVersion) ?? "19.8.15"
        self.wasmLoaded = try container.decodeIfPresent(Bool.self, forKey: .wasmLoaded) ?? false
        self.wasmTarget = try container.decodeIfPresent(String.self, forKey: .wasmTarget) ?? "unloaded"
        self.visibleWidth = try container.decodeIfPresent(Int.self, forKey: .visibleWidth) ?? 0
        self.highlightLength = try container.decodeIfPresent(Int.self, forKey: .highlightLength) ?? 0
        self.highlightHasANSI = try container.decodeIfPresent(Bool.self, forKey: .highlightHasANSI) ?? false
        self.diffCount = try container.decodeIfPresent(Int.self, forKey: .diffCount) ?? 0
        self.tuiOutputBytes = try container.decodeIfPresent(Int.self, forKey: .tuiOutputBytes) ?? 0
        self.tuiHasANSI = try container.decodeIfPresent(Bool.self, forKey: .tuiHasANSI) ?? false
        self.tuiContainsBrand = try container.decodeIfPresent(Bool.self, forKey: .tuiContainsBrand) ?? false
    }
}
