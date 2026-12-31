// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HarnessMac",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "HarnessSQLite", cSettings: [
            .define("SQLITE_ENABLE_FTS5"),
            .define("SQLITE_THREADSAFE", to: "1"),
            .define("SQLITE_DQS", to: "0"),
            .define("SQLITE_OMIT_LOAD_EXTENSION"),
        ]),
        .target(name: "HarnessKit", dependencies: ["HarnessSQLite"]),
        .executableTarget(name: "HarnessMac", dependencies: ["HarnessKit"]),
        .testTarget(name: "HarnessKitTests", dependencies: ["HarnessKit", "HarnessMac"]),
    ],
    swiftLanguageModes: [.v6]
)
