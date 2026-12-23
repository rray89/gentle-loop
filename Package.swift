// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "GentleLoop",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "GentleLoopCore", targets: ["GentleLoopCore"]),
        .library(name: "GentleLoopDesign", targets: ["GentleLoopDesign"]),
        .library(name: "GentleLoopMacUI", targets: ["GentleLoopMacUI"]),
        .executable(name: "GentleLoopMac", targets: ["GentleLoopMac"]),
        .executable(
            name: "GentleLoopReleaseBoundaryProbe",
            targets: ["GentleLoopReleaseBoundaryProbe"]
        ),
        .executable(name: "GentleLoopPlanCLI", targets: ["GentleLoopPlanCLI"]),
        .executable(
            name: "GentleLoopIconGenerator",
            targets: ["GentleLoopIconGenerator"]
        ),
    ],
    targets: [
        .target(
            name: "GentleLoopCore",
            path: "Packages/GentleLoopCore/Sources/GentleLoopCore"
        ),
        .target(
            name: "GentleLoopDesign",
            path: "Packages/GentleLoopDesign/Sources/GentleLoopDesign"
        ),
        .target(
            name: "GentleLoopMacUI",
            dependencies: [
                "GentleLoopCore",
                "GentleLoopDesign",
            ],
            path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI",
            resources: [
                .process("Resources"),
            ]
        ),
        .executableTarget(
            name: "GentleLoopMac",
            dependencies: ["GentleLoopMacUI"],
            path: "Apps/GentleLoopMac/App"
        ),
        .executableTarget(
            name: "GentleLoopReleaseBoundaryProbe",
            dependencies: ["GentleLoopMacUI"],
            path: "tools/GentleLoopReleaseBoundaryProbe"
        ),
        .executableTarget(
            name: "GentleLoopPlanCLI",
            dependencies: ["GentleLoopCore", "GentleLoopMacUI"],
            path: "Apps/GentleLoopPlanCLI"
        ),
        .executableTarget(
            name: "GentleLoopIconGenerator",
            dependencies: ["GentleLoopDesign"],
            path: "tools/GentleLoopIconGenerator"
        ),
        .testTarget(
            name: "GentleLoopCoreTests",
            dependencies: ["GentleLoopCore"],
            path: "Tests/GentleLoopCoreTests"
        ),
        .testTarget(
            name: "GentleLoopDesignTests",
            dependencies: ["GentleLoopDesign"],
            path: "Tests/GentleLoopDesignTests"
        ),
        .testTarget(
            name: "GentleLoopMacUITests",
            dependencies: [
                "GentleLoopDesign",
                "GentleLoopMacUI",
            ],
            path: "Tests/GentleLoopMacUITests",
            resources: [
                .copy("Resources/LegacyJournals"),
            ]
        ),
        .testTarget(
            name: "GentleLoopMacProductionUITests",
            dependencies: ["GentleLoopMacUI"],
            path: "Tests/GentleLoopMacProductionUITests"
        ),
    ]
)
