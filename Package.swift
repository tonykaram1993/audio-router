// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioRouter",
    platforms: [.macOS(.v15)],
    targets: [
        // Real time audio in C.
        .target(name: "RouterRT", linkerSettings: [.linkedFramework("CoreAudio")]),
        // All decisions, without any system calls.
        .target(name: "RouterCore"),
        // Talks to Core Audio.
        .target(name: "RouterAudio", dependencies: ["RouterCore", "RouterRT"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "AudioRouter", dependencies: ["RouterCore", "RouterAudio"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RouterCoreTests", dependencies: ["RouterCore"]),
    ]
)
