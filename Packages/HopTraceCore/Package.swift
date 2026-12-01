// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HopTraceCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HopTraceCore", targets: ["HopTraceCore"]),
        .library(name: "HopTraceEngine", targets: ["HopTraceEngine"]),
    ],
    targets: [
        // Probe engine. Portable (macOS and Linux) and free of full Foundation on Linux,
        // so the remote agent binary stays small (no ICU).
        .target(name: "HopTraceEngine"),
        // App-side code: storage, statistics, alerts, export. Re-exports HopTraceEngine.
        .target(name: "HopTraceCore", dependencies: ["HopTraceEngine"]),
        .executableTarget(name: "hoptrace-cli", dependencies: ["HopTraceCore"]),
        .testTarget(name: "HopTraceCoreTests", dependencies: ["HopTraceCore", "HopTraceEngine"]),
    ]
)
