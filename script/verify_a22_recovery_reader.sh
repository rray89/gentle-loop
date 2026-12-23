#!/usr/bin/env bash
set -euo pipefail

# Run verify_release_fixture_boundary.sh first. This compiles the exact pure
# reader/model sources both with and without DEBUG, using Release dependencies.
# No app or Lab is launched, and no store is opened.
A22_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
A22_BUILD="$(cd "$A22_ROOT" && swift build -c release --show-bin-path)"
A22_OUTPUT="$(mktemp -d /private/tmp/gentle-loop-a22-reader-parity.XXXXXX)"
A22_SOURCES="$A22_ROOT/Apps/GentleLoopMac/Sources/GentleLoopMacUI"
for A22_SOURCE in Models/M3TodayTimelineProjection.swift Models/M3TodayGoalsProjection.swift Support/M3TodayGoalsProjector.swift; do
  { printf 'import GentleLoopMacUI\n'; cat "$A22_SOURCES/$A22_SOURCE"; } > "$A22_OUTPUT/$(basename "$A22_SOURCE")"
done
for A22_MODE in debug non-debug; do
  A22_FLAGS=(-D A22_RECOVERY_READER_PROBE)
  if [[ "$A22_MODE" == debug ]]; then A22_FLAGS+=(-D DEBUG); fi
  xcrun swiftc -parse-as-library "${A22_FLAGS[@]}" \
    -I "$A22_BUILD/Modules" -module-cache-path "$A22_OUTPUT/module-cache" \
    "$A22_OUTPUT/M3TodayTimelineProjection.swift" "$A22_OUTPUT/M3TodayGoalsProjection.swift" \
    "$A22_OUTPUT/M3TodayGoalsProjector.swift" \
    "$A22_ROOT/Tests/GentleLoopMacUITests/M3TodayGoalsRecoveryWireTests.swift" \
    "$A22_BUILD"/GentleLoopCore.build/*.o "$A22_BUILD"/GentleLoopDesign.build/*.o \
    "$A22_BUILD"/GentleLoopMacUI.build/*.o -o "$A22_OUTPUT/$A22_MODE"
  "$A22_OUTPUT/$A22_MODE" > "$A22_OUTPUT/$A22_MODE.log"
done
cmp "$A22_OUTPUT/debug.log" "$A22_OUTPUT/non-debug.log"
cat "$A22_OUTPUT/non-debug.log"
printf 'A22 DEBUG/non-DEBUG reader parity passed; artifacts: %s\n' "$A22_OUTPUT"
