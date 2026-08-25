// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SyncRec",
    platforms: [.macOS(.v14)],
    targets: [
        // whisper.cpp dropped its own Package.swift in March 2025 in favour of
        // an official prebuilt XCFramework attached to every GitHub Release —
        // this binaryTarget is the direct equivalent, pinned to the same
        // release tag as Speakeasy (which uses the same model/weights setup).
        // Metal shaders are compiled from source embedded in the library
        // itself — no separate .bundle/.metallib to copy into the app bundle.
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/v1.9.2/whisper-v1.9.2-xcframework.zip",
            checksum: "af74fed13ea7f2d5ca2a39d9f58ec177713fafd7cab63aef4e27b79f3ceca80b"
        ),
        // Перехват Objective-C исключений: Swift их не ловит, а AVFoundation
        // бросает — `installTapOnBus:` роняла приложение трижды за двое суток.
        .target(
            name: "CSyncRecException",
            path: "Sources/CSyncRecException"
        ),
        .executableTarget(
            name: "SyncRec",
            dependencies: ["whisper", "CSyncRecException"],
            path: "Sources/SyncRec",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SyncRecTests",
            dependencies: ["SyncRec"],
            path: "Tests/SyncRecTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
