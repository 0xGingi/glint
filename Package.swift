// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Glint",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Glint", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
