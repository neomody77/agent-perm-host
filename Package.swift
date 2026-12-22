// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentPermHost",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AgentPermHost", targets: ["AgentPermHost"]),
        .executable(name: "agent-host", targets: ["agent-host"])
    ],
    targets: [
        .target(
            name: "SharedProtocol",
            path: "Sources/SharedProtocol"
        ),
        .executableTarget(
            name: "AgentPermHost",
            dependencies: ["SharedProtocol"],
            path: "Sources/AgentPermHostApp"
        ),
        .executableTarget(
            name: "agent-host",
            dependencies: ["SharedProtocol"],
            path: "Sources/AgentHostCLI"
        )
    ]
)
