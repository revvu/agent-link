// swift-tools-version: 6.2
import PackageDescription

// Build products one at a time (`swift build --product …`, as the Makefile does): swift-argument-parser's manual
// plugin fails to link against the Command Line Tools' PackagePlugin, and a whole-package build compiles every
// plugin in the graph, while a product build compiles only what the product needs.
let package = Package(
    name: "AgentLink",
    platforms: [.macOS("26.0")],
    products: [
        // The client apps link: Foundation only, so it adds nothing to an app's dependency graph.
        .library(name: "AgentLink", targets: ["AgentLink"]),
        .executable(name: "agentlinkd", targets: ["agentlinkd"]),
        .executable(name: "agent-link", targets: ["agent-link"]),
    ],
    dependencies: [
        // Exact, so a new release of either reaches the daemon only by a change here. An app that links AgentLink
        // needs neither.
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.6.1"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.2"),
    ],
    targets: [
        .target(name: "AgentLink"),
        // The settings the daemon reads and only the agent-link command writes, kept out of the client library.
        .target(name: "AgentLinkSettings"),
        .target(name: "AgentLinkDaemon", dependencies: [
            "AgentLink",
            "AgentLinkSettings",
            .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .executableTarget(name: "agentlinkd", dependencies: ["AgentLinkDaemon"]),
        .executableTarget(name: "agent-link", dependencies: [
            "AgentLink",
            "AgentLinkSettings",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        // Fixtures (a stand-in claude and recorded Claude Code streams) are read from the source folder.
        .testTarget(name: "AgentLinkTests", dependencies: [
            "AgentLink", "AgentLinkDaemon", "AgentLinkSettings", "agent-link",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ], exclude: ["Fixtures"]),
    ],
    swiftLanguageModes: [.v5]
)
