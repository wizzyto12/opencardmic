// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "OpenCardMicCore",
    targets: [
        .target(name: "OpenCardMic", path: "Sources/OpenCardMic"),
        .testTarget(name: "OpenCardMicCoreTests", dependencies: ["OpenCardMic"], path: "Tests/OpenCardMicCoreTests"),
    ]
)
