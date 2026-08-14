// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SyncRec",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SyncRec",
            path: "Sources/SyncRec",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
