// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "sayless",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "sayless", targets: ["App"]),
    ],
    targets: [
        .target(
            name: "Contract",
            path: "Sources/Contract"
        ),
        .target(
            name: "Look",
            dependencies: ["Contract"],
            path: "Sources/Look",
            resources: [
                .process("Resources")
            ]
        ),
        .target(
            name: "State",
            dependencies: ["Contract"],
            path: "Sources/State"
        ),
        .target(
            name: "SaylessSystem",
            dependencies: ["Contract", "State"],
            path: "Sources/System"
        ),
        .target(
            name: "HUD",
            dependencies: ["Contract", "Look", "State"],
            path: "Sources/HUD"
        ),
        .target(
            name: "Menu",
            dependencies: ["Contract", "Look"],
            path: "Sources/Menu"
        ),
        .target(
            name: "Setup",
            dependencies: ["Contract", "Look"],
            path: "Sources/Setup"
        ),
        .target(
            name: "Training",
            dependencies: ["Contract", "Look"],
            path: "Sources/Training"
        ),
        .executableTarget(
            name: "App",
            dependencies: ["Contract", "Look", "State", "SaylessSystem", "HUD", "Menu", "Setup", "Training"],
            path: "Sources/App"
        ),
        .testTarget(
            name: "ContractTests",
            dependencies: ["Contract", "Look"],
            path: "Tests/ContractTests"
        ),
        .testTarget(
            name: "StateTests",
            dependencies: ["State", "Contract"],
            path: "Tests/StateTests"
        ),
        .testTarget(
            name: "SystemTests",
            dependencies: ["SaylessSystem", "State", "Contract"],
            path: "Tests/SystemTests"
        ),
        .testTarget(
            name: "HUDTests",
            dependencies: ["HUD", "Look", "Contract", "State"],
            path: "Tests/HUDTests"
        ),
        .testTarget(
            name: "MenuTests",
            dependencies: ["Menu", "Look", "Contract"],
            path: "Tests/MenuTests"
        ),
        .testTarget(
            name: "SetupTests",
            dependencies: ["Setup", "Look", "Contract"],
            path: "Tests/SetupTests"
        ),
        .testTarget(
            name: "TrainingTests",
            dependencies: ["Training", "Look", "Contract"],
            path: "Tests/TrainingTests"
        ),
    ]
)
