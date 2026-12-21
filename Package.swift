// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SkillX",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "SkillXCore",
            targets: ["SkillXCore"]
        ),
        .executable(
            name: "SkillXApp",
            targets: ["SkillXApp"]
        )
    ],
    targets: [
        .target(
            name: "SkillXCore",
            path: "Sources/SkillXCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "SkillXApp",
            dependencies: ["SkillXCore"],
            path: "Sources/SkillXApp",
            resources: [
                .copy("Resources/AgentIcons")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "SkillXCoreTests",
            dependencies: ["SkillXCore"],
            path: "Tests/SkillXCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
