// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "NotTennaPodCore",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [.library(name: "NotTennaPodCore", targets: ["NotTennaPodCore"])],
    dependencies: [.package(url: "https://github.com/scinfu/SwiftSoup.git", exact: "2.13.9")],
    targets: [
        .binaryTarget(name: "CFFmpegCodec", path: "Vendor/CFFmpegCodec.xcframework"),
        // The write-budget SQLite VFS of bulk synchronization work (a reserve of free space it never uses).
        .target(name: "SQLiteBudget", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "NotTennaPodCore", dependencies: ["SwiftSoup", "CFFmpegCodec", "SQLiteBudget"]),
        .testTarget(
            name: "NotTennaPodCoreTests",
            dependencies: ["NotTennaPodCore"],
            resources: [.copy("Fixtures")]
        )
    ],
    swiftLanguageModes: [.v6]
)
