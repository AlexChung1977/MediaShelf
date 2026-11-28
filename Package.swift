// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MediaShelf",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "MediaShelfCore", targets: ["MediaShelfCore"]),
        .executable(name: "MediaShelf", targets: ["MediaShelfApp"]),
        .executable(name: "mediashelf-cli", targets: ["MediaShelfCLI"]),
    ],
    targets: [
        .target(
            name: "MediaShelfCore",
            path: "Sources/MediaShelfCore"
        ),
        // Download, capture, and trim tools, vendored from the former FrameKeep repo.
        .target(
            name: "FramekeepKit",
            path: "Sources/FramekeepKit",
            swiftSettings: [
                .define("FRAMEKEEP_KIT"),
            ]
        ),
        .executableTarget(
            name: "MediaShelfApp",
            dependencies: [
                "MediaShelfCore",
                .target(name: "FramekeepKit", condition: .when(platforms: [.macOS])),
            ],
            path: "Apps/MediaShelf/MediaShelf"
        ),
        .executableTarget(
            name: "MediaShelfCLI",
            dependencies: ["MediaShelfCore"],
            path: "Sources/MediaShelfCLI"
        ),
        .testTarget(
            name: "MediaShelfCoreTests",
            dependencies: ["MediaShelfCore"],
            path: "Tests/MediaShelfCoreTests"
        ),
    ]
)
