// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Squeeze",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Squeeze",
            path: "Sources/Squeeze"
        )
    ]
)
