// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "gch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "gch", targets: ["gch"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    ],
    targets: [
        // Platform-agnostic logic: schema, config, fetching, push state, HTTP parsing.
        .target(name: "GchCore", dependencies: ["Yams"]),
        // One binary: menu bar app (AppKit + SwiftUI) when launched normally, CLI when given arguments.
        .executableTarget(name: "gch", dependencies: [
            "GchCore",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "GchCoreTests", dependencies: ["GchCore"]),
    ]
)
