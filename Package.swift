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
        .library(name: "ForgeUI", targets: ["ForgeUI"]),
    ],
    targets: [
        .target(name: "ForgeKit"),
        .target(name: "ForgeUI", dependencies: ["ForgeKit"]),
        .testTarget(name: "ForgeKitTests", dependencies: ["ForgeKit"]),
        .testTarget(name: "ForgeUITests", dependencies: ["ForgeUI"]),
    ]
)
