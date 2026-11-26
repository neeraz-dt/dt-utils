// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PRQueue",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "PRQueue", path: "Sources"),
        .testTarget(name: "PRQueueTests", dependencies: ["PRQueue"], path: "Tests"),
    ]
)
