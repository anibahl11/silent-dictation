// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SilentDictation",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SilentDictation"),
        .testTarget(name: "SilentDictationTests", dependencies: ["SilentDictation"])
    ],
    // Swift 6 toolchain, Swift 5 language mode: the app predates strict concurrency checking.
    swiftLanguageModes: [.v5]
)
