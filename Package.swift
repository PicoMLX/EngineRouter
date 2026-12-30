// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "EngineRouter",
    // The same floor as PicoCore, the first app layer built on this package.
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "EngineRouter",
            targets: ["EngineRouter"]
        ),
        // macOS only. Loads a Local Code library you build yourself; see the
        // licence note in the README.
        .library(
            name: "EngineRouterLocalCode",
            targets: ["EngineRouterLocalCode"]
        ),
        // macOS only. Loads a TensorFold library you build from the fork.
        .library(
            name: "EngineRouterTensorFold",
            targets: ["EngineRouterTensorFold"]
        ),
        // macOS only. Loads an mlx-serve library you build from the fork.
        .library(
            name: "EngineRouterMLXServe",
            targets: ["EngineRouterMLXServe"]
        ),
        // macOS only. Talks to a helper process that runs vmlx-swift, the
        // engine the Osaurus app uses. The helper is its own package, in
        // Helpers/VMLX, because vmlx-swift cannot share a build with mlx-swift.
        .library(
            name: "EngineRouterVMLX",
            targets: ["EngineRouterVMLX"]
        ),
        .library(name: "EngineRouterChat", targets: ["EngineRouterChat"]),
        // MLX models, run with mlx-swift-lm.
        .library(
            name: "EngineRouterMLX",
            targets: ["EngineRouterMLX"]
        ),
        // macOS only. Engines in another process: the client an app uses, and
        // the server the process that runs them uses, which speak one versioned
        // set of messages over a pair of pipes that XPC can hand over.
        .library(
            name: "EngineRouterRemote",
            targets: ["EngineRouterRemote"]
        ),
    ],
    dependencies: [
        // The PicoMLX forks, on the branch PicoCore builds against. SwiftPM
        // wants one branch requirement for a package across the whole graph,
        // and mlx-swift-lm's manifest names mlx-swift's, so these two and
        // PicoCore's move together.
        .package(url: "https://github.com/PicoMLX/mlx-swift-lm", branch: "pico/integration"),
        .package(url: "https://github.com/PicoMLX/mlx-swift", branch: "pico/integration"),
        // The tokenizer loader macro in MLXHuggingFace expands to code that uses Tokenizers.
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.4.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "EngineRouter",
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterLocalCode",
            dependencies: ["EngineRouter"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterTensorFold",
            dependencies: ["EngineRouter"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterMLXServe",
            dependencies: ["EngineRouter"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterVMLX",
            dependencies: ["EngineRouter", "EngineRouterRemote"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterChat",
            dependencies: [
                "EngineRouter",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterMLX",
            dependencies: [
                "EngineRouter",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "EngineRouterRemote",
            dependencies: ["EngineRouter"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "EngineRouterTests",
            dependencies: [
                "EngineRouter", "EngineRouterChat", "EngineRouterLocalCode", "EngineRouterMLX", "EngineRouterMLXServe",
                "EngineRouterTensorFold", "EngineRouterVMLX", "EngineRouterRemote",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
    ]
)
