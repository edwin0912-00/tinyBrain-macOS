// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "tinyBrain",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "tinyBrain", targets: ["TinyBrain"])],
    targets: [
        .target(name: "TinyBrainCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "TinyBrain", dependencies: ["TinyBrainCore"]),
        .testTarget(name: "TinyBrainCoreTests", dependencies: ["TinyBrainCore"]),
        .testTarget(name: "TinyBrainAppTests", dependencies: ["TinyBrain", "TinyBrainCore"])
    ]
)
