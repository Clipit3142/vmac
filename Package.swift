// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "vmac",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "vmac", targets: ["vmac"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "VMacCore",
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "VMacPrivate",
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "vmac",
            dependencies: [
                "VMacCore",
                "VMacPrivate",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "VMacCoreTests", dependencies: ["VMacCore"]),
    ]
)
