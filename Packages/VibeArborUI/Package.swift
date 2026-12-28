// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "VibeArborUI",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "VibeArborUI",
            targets: ["VibeArborUI"]
        ),
    ],
    dependencies: [
        .package(path: "../VibeArborContracts"),
        .package(path: "../VibeArborCore"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.6"),
    ],
    targets: [
        .target(
            name: "VibeArborUI",
            dependencies: [
                .product(name: "VibeArborContracts", package: "VibeArborContracts"),
                .product(name: "VibeArborCore", package: "VibeArborCore"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
