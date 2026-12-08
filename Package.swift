// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacDisk",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MacDiskCore", targets: ["MacDiskCore"]),
        .executable(name: "macdisk", targets: ["macdisk-cli"]),
    ],
    targets: [
        .target(name: "MacDiskCore"),
        .executableTarget(name: "macdisk-cli", dependencies: ["MacDiskCore"]),
        .testTarget(name: "MacDiskCoreTests", dependencies: ["MacDiskCore"]),
    ]
)
