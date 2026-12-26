// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mac-message-mcp",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "MacMessageHelper", targets: ["MessageHelper"]),
        .executable(name: "mac-message-mcp", targets: ["MessageMCPServer"]),
        .library(name: "MessageMCPCore", targets: ["MessageMCPCore"])
    ],
    targets: [
        .target(
            name: "MessageMCPCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "MessageHelper",
            dependencies: ["MessageMCPCore"]
        ),
        .executableTarget(
            name: "MessageMCPServer",
            dependencies: ["MessageMCPCore"]
        ),
        .testTarget(
            name: "MessageMCPCoreTests",
            dependencies: ["MessageMCPCore"]
        )
    ]
)
