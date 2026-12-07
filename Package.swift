// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskCleaner",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "DiskCleaner", targets: ["DiskCleaner"]),
        .library(name: "DiskCleanerCore", targets: ["DiskCleanerCore"]),
    ],
    targets: [
        .target(name: "DiskCleanerCore"),
        .executableTarget(name: "DiskCleaner", dependencies: ["DiskCleanerCore"]),
        .testTarget(name: "DiskCleanerCoreTests", dependencies: ["DiskCleanerCore"]),
    ]
)
