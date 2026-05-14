// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacDL",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "MacDL",
            path: "Sources",
            exclude: [
                "Assets.xcassets",
                "mdl.icon"
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
