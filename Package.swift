// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Diskwise",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiskwiseCore", targets: ["DiskwiseCore"]),
        .executable(name: "diskwise", targets: ["diskwise-cli"]),
    ],
    targets: [
        .target(name: "DiskwiseCore", resources: [.copy("Resources/rules.json")]),
        .executableTarget(name: "diskwise-cli", dependencies: ["DiskwiseCore"]),
        .testTarget(name: "DiskwiseCoreTests", dependencies: ["DiskwiseCore"]),
    ]
)
