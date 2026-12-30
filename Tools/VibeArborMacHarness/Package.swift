// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "VibeArborMacHarness",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "vibearbor-mac", targets: ["vibearbor-mac"]),
    ],
    dependencies: [
        .package(path: "../../Packages/VibeArborCore"),
        .package(path: "../../Packages/VibeArborContracts"),
    ],
    targets: [
        .binaryTarget(
            name: "VibeArborRuntimeFullMac",
            path: "../../Native/build/macos/VibeArborRuntimeFullMac.xcframework"
        ),
        .binaryTarget(
            name: "VibeArborBiomeMac",
            path: "../../Native/build/macos/VibeArborBiomeMac.xcframework"
        ),
        .executableTarget(
            name: "vibearbor-mac",
            dependencies: [
                "VibeArborCore",
                "VibeArborContracts",
                "VibeArborRuntimeFullMac",
                "VibeArborBiomeMac",
            ],
            path: "Sources/VibeArborMacHarness",
            swiftSettings: [
                .define("VIBEARBOR_RUNTIME_FULL"),
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("sqlite3"),
                .linkedLibrary("c++"),
                .linkedLibrary("iconv"),
            ]
        ),
    ]
)
