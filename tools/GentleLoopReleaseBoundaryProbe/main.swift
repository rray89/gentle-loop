import Foundation

import GentleLoopMacUI

guard !AppBuildCapabilities.allowsFixtures else {
    throw ReleaseBoundaryProbeError.fixtureCapabilityEnabled
}

guard !AppBuildCapabilities.allowsTemporalLab else {
    throw ReleaseBoundaryProbeError.temporalLabEnabled
}

// Resolve the real Release bootstrap. No data directory or live runtime is
// started.
let releaseBootstrap = try AppBootstrap.make(
    configuration: .live,
    liveClock: {
        .init(
            wallTime: Date(timeIntervalSince1970: 1_788_800_000),
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        )
    },
    liveTimeZone: TimeZone(secondsFromGMT: 0)!,
    makeID: UUID.init
)
guard releaseBootstrap.host == nil, !releaseBootstrap.store.isPreview else {
    throw ReleaseBoundaryProbeError.fixtureBootstrapActivated
}

// Fixture appearance is inert in Release even if a caller supplies one.
for fixtureAppearance in [FixtureAppearance.system, .light, .dark] {
    guard GentleLoopAppearance.resolved(
        preference: .light, fixtureAppearance: fixtureAppearance
    ) == .light else {
        throw ReleaseBoundaryProbeError.fixtureAppearanceActivated
    }
}

let hostileArguments = [
    "Gentle Loop",
    "--gl-ui-testing",
    "--gl-host", "popover",
    "--gl-fixture", "focus-afternoon",
    "--gl-time", "2026-07-26T21:18:00Z",
    "--gl-time-zone", "America/Vancouver",
    "--gl-appearance", "dark",
    "--gl-temporary-store",
    "/private/tmp/gentle-loop-hostile-release",
]

let releaseResolved = try AppLaunchConfiguration.resolve(
    arguments: hostileArguments,
    allowsFixtures: AppBuildCapabilities.allowsFixtures
)
guard releaseResolved == .live else {
    throw ReleaseBoundaryProbeError.fixtureArgumentsActivated
}

let parserResolved = try AppLaunchConfiguration.resolve(
    arguments: hostileArguments,
    allowsFixtures: true
)
guard case .uiTest = parserResolved else {
    throw ReleaseBoundaryProbeError.hostileArgumentsNotParsed
}

// Hostile Lab-only and combined fixture arguments must resolve through the
// exact production resolver gate. Resolving must not create the requested root.
let hostileLabRoot = FileManager.default.temporaryDirectory.appending(
    path: "gentle-loop-hostile-lab-\(UUID().uuidString)"
)
for arguments in [
    ["Gentle Loop", "--gl-temporal-lab", "--gl-lab-clock", "paused",
     "--gl-speed", "60", "--gl-time", "2000-01-01T00:00:00Z",
     "--gl-temporary-store", hostileLabRoot.path],
    hostileArguments + ["--gl-temporal-lab", "--gl-lab-store", hostileLabRoot.path],
] {
    guard try AppLaunchConfiguration.resolve(
        arguments: arguments, allowsFixtures: AppBuildCapabilities.allowsFixtures
    ) == .live else { throw ReleaseBoundaryProbeError.fixtureArgumentsActivated }
}
guard !FileManager.default.fileExists(atPath: hostileLabRoot.path),
      try LiveDataStoreRoot.defaultURL().lastPathComponent == "Gentle Loop" else {
    throw ReleaseBoundaryProbeError.temporalLabEnabled
}

// Resolve only: this probe must never contend with or activate the maintainer's running app.
let productionLaunchScope = try M3ExecutorLaunchScope.resolve(arguments: [])
for arguments in [
    hostileArguments,
    ["--gl-launch-check-scope", "/private/tmp/gentle-loop-launch-check-00000000-0000-0000-0000-000000000000"],
    ["--gl-history-production-check-root", "/private/tmp/gentle-loop-hostile-release"],
] {
    let candidate = try M3ExecutorLaunchScope.resolve(arguments: arguments)
    guard candidate.isolatedDataRoot == nil,
          productionLaunchScope.isolatedDataRoot == nil else {
        throw ReleaseBoundaryProbeError.fixtureArgumentsActivated
    }
}
print("Release fixture, Temporal Lab and launch admission scope boundaries passed")

#if GL_HISTORY_RELEASE_PROBE && !DEBUG
try await ProductionHistoryReleaseProbe.run()
#endif

private enum ReleaseBoundaryProbeError: Error {
    case fixtureBootstrapActivated
    case fixtureCapabilityEnabled
    case fixtureAppearanceActivated
    case fixtureArgumentsActivated
    case hostileArgumentsNotParsed
    case temporalLabEnabled
}
