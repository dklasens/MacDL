// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacDL",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "MacDL",
            path: "Sources"
        )
    ]
)

