// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HopTraceCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HopTraceCore", targets: ["HopTraceCore"]),
    ],
    targets: [
        .target(name: "HopTraceCore"),
        .executableTarget(name: "hoptrace-cli", dependencies: ["HopTraceCore"]),
        .testTarget(name: "HopTraceCoreTests", dependencies: ["HopTraceCore"]),
    ]
)
