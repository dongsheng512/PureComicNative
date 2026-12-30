// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PureComic",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "DaemonClient", targets: ["DaemonClient"]),
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
        .library(name: "Library", targets: ["Library"]),
        .library(name: "Reader", targets: ["Reader"]),
        .library(name: "Enhance", targets: ["Enhance"]),
        .executable(name: "PureComic", targets: ["PureComic"]),
    ],
    targets: [
        .target(
            name: "DaemonClient"
        ),
        .target(
            name: "DesignSystem",
            resources: [.process("Resources")]
        ),
        .target(
            name: "Library",
            dependencies: ["DaemonClient", "DesignSystem"]
        ),
        .target(
            name: "Reader",
            dependencies: ["DaemonClient", "DesignSystem"]
        ),
        .target(
            name: "Enhance",
            dependencies: ["DaemonClient", "DesignSystem"]
        ),
        .executableTarget(
            name: "PureComic",
            dependencies: ["DaemonClient", "DesignSystem", "Library", "Reader", "Enhance"]
        ),
        .testTarget(
            name: "DaemonClientTests",
            dependencies: ["DaemonClient"]
        ),
        .testTarget(
            name: "LibraryTests",
            dependencies: ["Library", "DaemonClient"]
        ),
        .testTarget(
            name: "ReaderTests",
            dependencies: ["Reader", "DaemonClient"]
        ),
        .testTarget(
            name: "EnhanceTests",
            dependencies: ["Enhance", "DaemonClient", "DesignSystem"]
        ),
    ]
)
