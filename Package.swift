// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LidBreath",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "LidBreath", path: "Sources/LidBreath")
    ]
)
