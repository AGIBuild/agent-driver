// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "agent-driver",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "agent-driver", targets: ["agent-driver"]),
        .library(name: "AgentDriverCore", targets: ["AgentDriverCore"]),
        .library(name: "AgentDriverDarwin", targets: ["AgentDriverDarwin"])
    ],
    targets: [
        .target(
            name: "AgentDriverCore",
            path: "Sources/AgentDriverCore"
        ),
        .target(
            name: "AgentDriverDarwin",
            dependencies: ["AgentDriverCore"],
            path: "Sources/AgentDriverDarwin",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "agent-driver",
            dependencies: ["AgentDriverCore", "AgentDriverDarwin"],
            path: "Sources/agent-driver"
        ),
        .testTarget(
            name: "AgentDriverCoreTests",
            dependencies: ["AgentDriverCore"],
            path: "Tests/AgentDriverCoreTests"
        ),
        .testTarget(
            name: "AgentDriverDarwinTests",
            dependencies: ["AgentDriverCore", "AgentDriverDarwin"],
            path: "Tests/AgentDriverDarwinTests"
        )
    ]
)
