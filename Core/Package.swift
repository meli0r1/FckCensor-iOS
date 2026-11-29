// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "CensorCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "CensorCore", targets: ["CensorCore"])],
    targets: [.target(name: "CensorCore"), .testTarget(name: "CensorCoreTests", dependencies: ["CensorCore"])]
)
