// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MBG",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "MBG"),
        .testTarget(name: "MBGTests", dependencies: ["MBG"]),
    ]
)
