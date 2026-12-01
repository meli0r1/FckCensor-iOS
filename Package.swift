// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "CensorVisuals",
    platforms: [.macOS(.v13), .iOS(.v16)],
    dependencies: [.package(name: "CensorCore", path: "Core")],
    targets: [
        .target(name: "CensorVisuals",
            dependencies: [.product(name: "CensorCore", package: "CensorCore")],
            path: "FckCensor",
            sources: ["WaveAudioReactivity.swift", "WaveViewportVisibility.swift"]),
        .testTarget(name: "CensorVisualsTests",
            dependencies: ["CensorVisuals", .product(name: "CensorCore", package: "CensorCore")],
            path: "VisualTests")
    ]
)
