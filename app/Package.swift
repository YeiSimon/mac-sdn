// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacSDN",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "MacSDN", targets: ["MacSDN"]),
        .library(name: "NetswKit", targets: ["NetswKit"]),
    ],
    targets: [
        .target(name: "NetswKit"),
        .executableTarget(name: "MacSDN", dependencies: ["NetswKit"]),
        .testTarget(
            name: "NetswKitTests",
            dependencies: ["NetswKit"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
