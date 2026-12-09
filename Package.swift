// swift-tools-version:6.1

import PackageDescription

let package = Package(
    name: "whatsapp-mcp",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "WAProtocol", targets: ["WAProtocol"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.16.1"),  // the SDK's own; for `Transport`
    ],
    targets: [
        // WhatsApp's linked-device protocol: binary XML, Noise, Signal sessions, pairing, messages.
        .target(
            name: "WAProtocol",
            linkerSettings: [.linkedLibrary("z")]
        ),
        .testTarget(
            name: "WAProtocolTests",
            dependencies: ["WAProtocol"]
        ),
    ]
)
