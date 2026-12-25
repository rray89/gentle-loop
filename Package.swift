// swift-tools-version: 6.2

import PackageDescription

/// On CI each machine compiles only the test files it needs
/// (script/ci/test_shards.py). Without the variable everything is built.
let testFiles = Context.environment["GENTLE_LOOP_TEST_FILES"]?
    .split(separator: ",").map(String.init)

func testTarget(
    _ name: String,
    dependencies: [Target.Dependency],
    resources: [Resource]? = nil
) -> [Target] {
    let path = "Tests/\(name)"
    let sources = testFiles?.filter { $0.hasPrefix(path + "/") }
        .map { String($0.dropFirst(path.count + 1)) }
    // SwiftPM does not accept a target without sources.
    if sources?.isEmpty == true { return [] }
    return [.testTarget(
        name: name, dependencies: dependencies, path: path,
        sources: sources, resources: resources
    )]
}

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
    ]
)

package.targets += testTarget("GentleLoopCoreTests", dependencies: ["GentleLoopCore"])
package.targets += testTarget("GentleLoopDesignTests", dependencies: ["GentleLoopDesign"])
package.targets += testTarget(
    "GentleLoopMacUITests",
    dependencies: ["GentleLoopDesign", "GentleLoopMacUI"],
    resources: [.copy("Resources/LegacyJournals")]
)
package.targets += testTarget(
    "GentleLoopMacProductionUITests",
    dependencies: ["GentleLoopMacUI"]
)
