#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODULE_CACHE="$ROOT_DIR/.build/module-cache"
SWIFTPM_CACHE="$ROOT_DIR/.build/swiftpm-cache"
SWIFTPM_CONFIG="$ROOT_DIR/.build/swiftpm-config"
SWIFTPM_SECURITY="$ROOT_DIR/.build/swiftpm-security"
APP_ENTRY="$ROOT_DIR/Apps/GentleLoopMac/App/GentleLoopApp.swift"

if [[ "$(grep -Fc 'AppLaunchConfiguration.resolve(' "$APP_ENTRY")" -ne 1 ]]; then
  echo "Release boundary failed: shipping launch resolver call count changed" >&2
  exit 1
fi

if [[ "$(grep -Fc 'allowsFixtures: AppBuildCapabilities.allowsFixtures' "$APP_ENTRY")" -ne 1 ]]; then
  echo "Release boundary failed: shipping launch bypasses build capability" >&2
  exit 1
fi

if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

export CLANG_MODULE_CACHE_PATH="$MODULE_CACHE"
export SWIFTPM_MODULECACHE_OVERRIDE="$MODULE_CACHE"

mkdir -p \
  "$MODULE_CACHE" \
  "$SWIFTPM_CACHE" \
  "$SWIFTPM_CONFIG" \
  "$SWIFTPM_SECURITY"

swift build \
  --disable-sandbox \
  --configuration release \
  --cache-path "$SWIFTPM_CACHE" \
  --config-path "$SWIFTPM_CONFIG" \
  --security-path "$SWIFTPM_SECURITY" \
  --product GentleLoopReleaseBoundaryProbe \
  -Xswiftc -warnings-as-errors

swift build \
  --disable-sandbox \
  --configuration release \
  --cache-path "$SWIFTPM_CACHE" \
  --config-path "$SWIFTPM_CONFIG" \
  --security-path "$SWIFTPM_SECURITY" \
  --product GentleLoopMac \
  -Xswiftc -warnings-as-errors

# The app bundle also carries the command-line tool, so its optimized build must
# succeed too.
swift build \
  --disable-sandbox \
  --configuration release \
  --cache-path "$SWIFTPM_CACHE" \
  --config-path "$SWIFTPM_CONFIG" \
  --security-path "$SWIFTPM_SECURITY" \
  --product GentleLoopPlanCLI \
  -Xswiftc -warnings-as-errors

BUILD_DIR="$(
  swift build \
    --disable-sandbox \
    --configuration release \
    --cache-path "$SWIFTPM_CACHE" \
    --config-path "$SWIFTPM_CONFIG" \
    --security-path "$SWIFTPM_SECURITY" \
    --show-bin-path
)"

"$BUILD_DIR/GentleLoopReleaseBoundaryProbe"

if strings "$BUILD_DIR/GentleLoopMac" \
  | grep -Eq 'InjectedFailure|Show validation failure|Show local write failure'; then
  echo "Release boundary failed: Settings failure injection leaked into the app" >&2
  exit 1
fi

if strings "$BUILD_DIR/GentleLoopMac" \
  | grep -E 'TEMPORAL LAB|TemporalLabClock|TemporalLabSession|TemporalLabWindow|TemporalLabCommands|GentleLoopTemporalLab|M3RestPresentationLab|M3DisplayOwnershipLab|A13 · Display Ownership|Load pointer-secondary example|Load frontmost fallback example|Load primary fallback example|M3ProtectedRestLab|M3TodayCurrentStatusLab|Load A20 Example|gentle-loop-a20-|a20-current.sqlite|M3TodayTimelineLab|M3TodayTimelineRecordedExamples|Load A21 Example|a21-timeline.sqlite|M3TodayGoalsLab|Load A22 Example|a22-goals.sqlite|M3B04DSTLab|Load B04 DST Example|b04-dst.sqlite|gentle-loop-b04-|M3DayBoundaryLab|day-boundary.sqlite|gentle-loop-b02-|M3B01ResolutionLab|Load B01 Travel Example|b01-resolution.sqlite|gentle-loop-b01-|Protected Rest · A15 isolated Lab|Load isolated A15 fixture|A12 · Rest Presentation Modes|Load tracking-end Rest|lab-v1.sqlite|LegacyMigrationLab|Run Recoverable Failure|Example migrated and reopened'; then
  echo "Release boundary failed: Temporal Lab entry, clock or store leaked into the app" >&2
  exit 1
fi

if strings "$BUILD_DIR/GentleLoopMac" | grep -E 'gl-launch-check-scope|gentle-loop-launch-check-|makeOwnedTestScope|sendMalformedAcknowledgmentForTesting'; then
  echo "Release boundary failed: isolated launch-check scope leaked into the app" >&2
  exit 1
fi
if ! nm "$BUILD_DIR/GentleLoopMac" | grep 'M3ProductionExecutorAdmission' >/dev/null; then
  echo "Release boundary failed: production launch admission missing" >&2
  exit 1
fi
