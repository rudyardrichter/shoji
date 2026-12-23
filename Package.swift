// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "shoji",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ShojiCore"),
        .executableTarget(name: "shoji", dependencies: ["ShojiCore"]),
        // `@testable import` in a release build requires `-enable-testing`, so
        // build the release `shoji` with `--product shoji`.
        .executableTarget(name: "dev", dependencies: ["ShojiCore"]),
    ]
)
