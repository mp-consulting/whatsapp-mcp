// swift-tools-version:6.1

import PackageDescription

let package = Package(
    name: "whatsapp-mcp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "whatsapp-mcp", targets: ["whatsapp-mcp"]),
        .executable(name: "WhatsAppMCPBar", targets: ["WhatsAppMCPBar"]),
        .library(name: "WAProtocol", targets: ["WAProtocol"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.16.1"),  // the SDK's own; for `Transport`
        .package(url: "https://github.com/mp-consulting/menubar-kit.git", from: "0.4.0"),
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
        // The local copy of the chats: SQLite with full-text search. What the tools read.
        .target(
            name: "WhatsAppStore",
            dependencies: [.target(name: "CSQLite", condition: .when(platforms: [.linux]))],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // The system's SQLite where the SDK has no SQLite3 module (Linux: the image Glama reads the tools from).
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        // The daemon: holds the connection, files what arrives into the store, sends what the tools ask for.
        .target(
            name: "WhatsAppLink",
            dependencies: ["WAProtocol", "WhatsAppStore"]
        ),
        // MCP tool surface, settings, approvals, activity log, remote access.
        .target(
            name: "WhatsAppMCPKit",
            dependencies: [
                "WhatsAppStore",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(
            name: "whatsapp-mcp",
            dependencies: ["WhatsAppStore", "WhatsAppMCPKit", "WhatsAppFixtures", .target(name: "WhatsAppLink", condition: .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "WhatsAppMCPBar",
            dependencies: [
                "WhatsAppStore", "WhatsAppLink", "WhatsAppMCPKit",
                .product(name: "MPMenuBarKit", package: "menubar-kit"),
            ]
        ),
        // A made-up account for tests, screenshots and the Linux build.
        .target(
            name: "WhatsAppFixtures",
            dependencies: ["WhatsAppStore"]
        ),
        .testTarget(
            name: "WhatsAppMCPKitTests",
            dependencies: ["WhatsAppMCPKit", "WhatsAppFixtures", .product(name: "MCP", package: "swift-sdk")]
        ),
        .testTarget(
            name: "WhatsAppLinkTests",
            dependencies: ["WhatsAppLink", "WAProtocol", "WhatsAppStore"]
        ),
        .testTarget(
            name: "WhatsAppStoreTests",
            dependencies: ["WhatsAppStore"]
        ),
    ]
)
