// swift-tools-version: 6.4
import PackageDescription

// Remove a Person's face benchmark, on the Mac, on public photos only (docs/iphone-app.md, Remove a Person). FaceIdentity.swift is the phone's
// own file (a symlink), so the benchmark measures exactly what the phone runs; the grouping is EsojiCore's.
let package = Package(
    name: "face-bench",
    platforms: [.macOS(.v26)],
    dependencies: [.package(path: "../../Core")],
    targets: [
        .executableTarget(name: "face-bench", dependencies: [.product(name: "EsojiCore", package: "Core")],
                          path: "Sources", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
