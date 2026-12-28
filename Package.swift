// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "xrunner",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "XRunnerCore"),
        .executableTarget(name: "xrunner", dependencies: ["XRunnerCore"]),
        .executableTarget(name: "XRunnerApp", dependencies: ["XRunnerCore"]),
        .testTarget(name: "XRunnerCoreTests", dependencies: ["XRunnerCore"]),
    ]
)
