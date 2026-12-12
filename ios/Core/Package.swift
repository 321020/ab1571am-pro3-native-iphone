// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EarbudCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "EarbudCore", targets: ["EarbudCore"])],
    targets: [
        .target(name: "EarbudCore"),
        .testTarget(name: "EarbudCoreTests", dependencies: ["EarbudCore"])
    ]
)
