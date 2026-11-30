// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "OpenCardMic",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "OpenCardMic", targets: ["OpenCardMic"]),
    ],
    targets: [
        .target(
            name: "OpenCardMic",
            exclude: ["Info.plist"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
