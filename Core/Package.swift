// swift-tools-version: 6.4
import PackageDescription

// esoji's ranking logic in Swift, for the iPhone (which can't run the Python worker) and later the Mac.
// No UI, no PhotoKit, no network: an index in, ranked photo ids out. System SQLite3 and Accelerate only.
let package = Package(
    name: "EsojiCore",
    platforms: [.macOS(.v26), .iOS(.v27)],
    products: [
        .library(name: "EsojiCore", targets: ["EsojiCore"]),
        .executable(name: "esoji-core", targets: ["esoji-core"]),
    ],
    targets: [
        .target(name: "EsojiCore", resources: [.copy("Resources/index.sql")],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "esoji-core", dependencies: ["EsojiCore"]),
        .testTarget(name: "EsojiCoreTests", dependencies: ["EsojiCore"], exclude: ["understand.json"]),
    ]
)
