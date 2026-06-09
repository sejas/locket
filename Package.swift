// swift-tools-version:6.0
import PackageDescription

// NOTE: Command Line Tools (no Xcode) ships neither XCTest nor swift-testing,
// so we can't use a test target. Verification runs via the app binary's
// `--selfcheck` mode (see SelfCheck.swift), invoked from scripts/.
let package = Package(
    name: "Locket",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "Locket",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/Locket"
        ),
    ]
)
