// swift-tools-version: 6.4
// Staged by build.sh. Each worker gets a separate SwiftPM graph.
import Foundation
import PackageDescription

let layr = FileManager.default.fileExists(atPath: "Sources/Worker/Layr.swift")
let settings: [SwiftSetting] = [.enableUpcomingFeature("ApproachableConcurrency")]
let package = Package(
    name: "NativeWorker",
    platforms: [.macOS(layr ? "26.2" : "26.4")],
    dependencies: [
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
    ],
    targets: [
        .target(name: "EngineRouter", swiftSettings: settings),
        .target(name: "EngineRouterRemote", dependencies: ["EngineRouter"], swiftSettings: settings),
    ]
)
var worker: [Target.Dependency] = [
    "EngineRouter", "EngineRouterRemote", .product(name: "Tokenizers", package: "swift-transformers"),
]
if layr {
    package.dependencies.append(.package(path: "Vendor/mlx-swift"))
    func mlx(_ name: String) -> Target.Dependency { .product(name: name, package: "mlx-swift") }
    // Only the raw-ID Qwen4 runner and its model libraries. No benchmark harness or HTTP server.
    package.targets += [
        .target(name: "MLXLMCommon", dependencies: [
            mlx("MLX"), mlx("MLXNN"), mlx("MLXOptimizers"), mlx("MLXFast"), mlx("MLXRandom"), mlx("Cmlx"),
        ], path: "Vendor/mlx-swift-lm/Libraries/MLXLMCommon", exclude: ["README.md"], resources: [
            .copy("ContinuousBatchingV2/Paged/pagedattention.metal"), .copy("Resources/Qwen4Metal"),
        ]),
        .target(name: "MLXLLM", dependencies: [
            "MLXLMCommon", mlx("MLX"), mlx("MLXNN"), mlx("MLXOptimizers"),
        ], path: "Vendor/mlx-swift-lm/Libraries/MLXLLM", exclude: ["README.md"]),
        .target(name: "MLXRunners", dependencies: ["MLXLMCommon", "MLXLLM", mlx("MLX")]),
    ]
    worker += ["MLXRunners", "MLXLMCommon", mlx("MLX")]
}
package.targets.append(.executableTarget(name: "Worker", dependencies: worker, swiftSettings: settings))
