// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "CanonTether",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PTPCore",
            targets: ["PTPCore"]
        ),
        .library(
            name: "MediaPipeline",
            targets: ["MediaPipeline"]
        ),
        .library(
            name: "CameraSession",
            targets: ["CameraSession"]
        )
    ],
    targets: [
        .target(
            name: "PTPCore",
            path: "Sources/PTPCore"
        ),
        .target(
            name: "MediaPipeline",
            path: "Sources/MediaPipeline"
        ),
        .target(
            name: "CameraSession",
            dependencies: ["PTPCore", "MediaPipeline"],
            path: "Sources/CameraSession"
        ),
        .testTarget(
            name: "PTPCoreTests",
            dependencies: ["PTPCore"],
            path: "Tests/PTPCoreTests"
        ),
        .testTarget(
            name: "MediaPipelineTests",
            dependencies: ["MediaPipeline"],
            path: "Tests/MediaPipelineTests"
        ),
        .testTarget(
            name: "CameraSessionTests",
            dependencies: ["CameraSession", "PTPCore", "MediaPipeline"],
            path: "Tests/CameraSessionTests"
        )
    ]
)
