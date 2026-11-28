// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ForgeUIDemo",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "ForgeKit", path: "../..")],
    targets: [
        .target(name: "DemoContent", dependencies: [.product(name: "ForgeKit", package: "ForgeKit")]),
        .executableTarget(name: "ReviewDemo", dependencies: [
            "DemoContent", .product(name: "ForgeUI", package: "ForgeKit"),
        ]),
        .executableTarget(name: "BuildDemo", dependencies: [
            "DemoContent", .product(name: "ForgeUI", package: "ForgeKit"),
        ]),
    ]
)
