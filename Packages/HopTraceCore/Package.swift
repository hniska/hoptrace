// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HopTraceCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HopTraceCore", targets: ["HopTraceCore"]),
        .library(name: "HopTraceEngine", targets: ["HopTraceEngine"]),
        .executable(name: "hoptrace-agent", targets: ["hoptrace-agent"]),
    ],
    targets: [
        // Probe engine. Portable (macOS and Linux) and free of full Foundation on Linux,
        // so the remote agent binary stays small (no ICU).
        .target(name: "HopTraceEngine"),
        // App-side code: storage, statistics, alerts, export. Re-exports HopTraceEngine.
        .target(name: "HopTraceCore", dependencies: ["HopTraceEngine"]),
        // Remote trace agent. Depends only on the engine, so Linux builds stay free of ICU.
        .executableTarget(name: "hoptrace-agent", dependencies: ["HopTraceEngine"]),
        .executableTarget(name: "hoptrace-cli", dependencies: ["HopTraceCore"]),
        // hoptrace-agent: the remote-run tests upload the real agent (built for this Mac).
        .testTarget(name: "HopTraceCoreTests", dependencies: ["HopTraceCore", "HopTraceEngine", "hoptrace-agent"]),
    ]
)
