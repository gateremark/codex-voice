// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CodexVoice",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "CodexVoiceCore", targets: ["CodexVoiceCore"]),
        .executable(name: "CodexVoice", targets: ["CodexVoiceApp"]),
        .executable(name: "codexvoice-probe", targets: ["CodexVoiceProbe"])
    ],
    targets: [
        .target(
            name: "CodexVoiceCore"
        ),
        .executableTarget(
            name: "CodexVoiceProbe",
            dependencies: ["CodexVoiceCore"]
        ),
        .executableTarget(
            name: "CodexVoiceApp",
            dependencies: ["CodexVoiceCore"]
        ),
        .testTarget(
            name: "CodexVoiceCoreTests",
            dependencies: ["CodexVoiceCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
