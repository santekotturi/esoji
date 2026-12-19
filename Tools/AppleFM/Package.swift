// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AppleFM",
    platforms: [.macOS(.v26)],
    targets: [.executableTarget(name: "apple-fm", swiftSettings: [.swiftLanguageMode(.v5)])]
)
