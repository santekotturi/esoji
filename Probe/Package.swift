// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LibraryProbe",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "LibraryProbe",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
