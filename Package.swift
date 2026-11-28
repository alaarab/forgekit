// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ForgeKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "ForgeKit", targets: ["ForgeKit"]),
        .library(name: "ForgeKitTesting", targets: ["ForgeKitTesting"]),
    ],
    targets: [
        .target(name: "ForgeKit"),
        .target(name: "ForgeKitTesting", dependencies: ["ForgeKit"]),
        .testTarget(
            name: "ForgeKitTests",
            dependencies: ["ForgeKit", "ForgeKitTesting"]
        ),
    ]
)
