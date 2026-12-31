// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NanoOnWatchCore",
    platforms: [
        .watchOS("27.0"),
        .iOS("26.0"),
        .macOS(.v15),
        .tvOS("27.0"),
    ],
    products: [
        .library(
            name: "NanoOnWatchCore",
            targets: ["NanoOnWatchCore"]
        ),
    ],
    targets: [
        .target(
            name: "NanoOnWatchCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "NanoOnWatchCoreTests",
            dependencies: ["NanoOnWatchCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
