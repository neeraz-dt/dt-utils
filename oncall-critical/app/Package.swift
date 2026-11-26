// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "OncallCritical",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "OncallCritical", path: "Sources")]
)
