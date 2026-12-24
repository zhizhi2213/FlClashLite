// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FlClashHost",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "FlClashHostCore", targets: ["FlClashHostCore"]),
        .executable(name: "FlClashHost", targets: ["FlClashHost"]),
    ],
    targets: [
        .target(
            name: "FlClashHostCore",
            path: "Sources/FlClashHostCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CryptoKit"),
            ]
        ),
        .executableTarget(
            name: "FlClashHost",
            dependencies: ["FlClashHostCore"],
            path: "Sources/FlClashHost"
        ),
        .testTarget(
            name: "FlClashHostTests",
            dependencies: ["FlClashHostCore"],
            path: "Tests/FlClashHostTests"
        ),
    ]
)
