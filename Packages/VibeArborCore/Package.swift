// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "VibeArborCore",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "VibeArborCore",
            targets: ["VibeArborCore"]
        ),
    ],
    dependencies: [
        .package(path: "../VibeArborContracts"),
    ],
    targets: [
        .target(
            name: "VibeArborCore",
            dependencies: [
                .product(name: "VibeArborContracts", package: "VibeArborContracts"),
            ],
            resources: [
                .copy("OmpStats/StatsWeb"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
        .testTarget(
            name: "VibeArborCoreTests",
            dependencies: [
                "VibeArborCore",
                .product(name: "VibeArborContracts", package: "VibeArborContracts"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
