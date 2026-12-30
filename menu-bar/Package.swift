// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "stats-menu-bar",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "stats-menu-bar", targets: ["stats-menu-bar"]),
    ],
    targets: [
        .target(
            name: "StatsMenuBarCore",
            path: "Sources/StatsMenuBarCore"
        ),
        .executableTarget(
            name: "stats-menu-bar",
            dependencies: ["StatsMenuBarCore"],
            path: "Sources/StatsMenuBar"
        ),
        .testTarget(
            name: "StatsMenuBarCoreTests",
            dependencies: ["StatsMenuBarCore"],
            path: "Tests/StatsMenuBarCoreTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
