// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "claude-swift",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        // Messages, batches, models, files, skills, user profiles, and their beta versions.
        .library(name: "Claude", targets: ["Claude"]),
        // Managed Agents: agents, sessions, environments, vaults, memory stores…
        .library(name: "ClaudeAgents", targets: ["ClaudeAgents"]),
        // Organization administration and compliance.
        .library(name: "ClaudeAdmin", targets: ["ClaudeAdmin"]),
        // Apple's @Generable types as tool inputs and typed replies (macOS 26, iOS 26).
        .library(name: "ClaudeFoundationModels", targets: ["ClaudeFoundationModels"]),
    ],
    targets: [
        .target(name: "Claude"),
        .target(name: "ClaudeAgents", dependencies: ["Claude"]),
        .target(name: "ClaudeAdmin", dependencies: ["Claude"]),
        .target(name: "ClaudeFoundationModels", dependencies: ["Claude"]),
        .executableTarget(name: "Chat", dependencies: ["Claude"], path: "Examples/Chat"),
        .testTarget(
            name: "ClaudeTests",
            dependencies: ["Claude", "ClaudeAgents", "ClaudeAdmin", "ClaudeFoundationModels"]),
    ]
)
