// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EarbudCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "EarbudCore", targets: ["EarbudCore"])],
    targets: [
        .systemLibrary(name: "CHash", pkgConfig: "openssl", providers: [.apt(["libssl-dev"])]),
        .target(name: "EarbudCore", dependencies: [
            .target(name: "CHash", condition: .when(platforms: [.linux]))
        ]),
        .testTarget(name: "EarbudCoreTests", dependencies: ["EarbudCore"])
    ]
)
