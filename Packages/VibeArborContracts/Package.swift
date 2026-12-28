// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "VibeArborContracts",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "VibeArborContracts",
            targets: ["VibeArborContracts"]
        ),
    ],
    targets: [
        .target(
            name: "VibeArborContracts"
        ),
        .testTarget(
            name: "VibeArborContractsTests",
            dependencies: ["VibeArborContracts"]
        ),
    ]
)
