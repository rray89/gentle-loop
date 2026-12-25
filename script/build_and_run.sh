#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
APP_NAME="Gentle Loop"
PRODUCT_NAME="GentleLoopMac"
ICON_GENERATOR_PRODUCT="GentleLoopIconGenerator"
BUNDLE_ID="com.gentleloop.mac"
STAGE_ONLY=0

SWIFT_CONFIGURATION="debug"
case "$MODE" in
  stage|--stage|stage-scheduled-rest)
    STAGE_ONLY=1
    ;;
  stage-release)
    # The ordinary Release bundle: no fixtures, Temporal Lab or Debug hooks.
    # Staged only; launching it opens the person's real calendar.
    STAGE_ONLY=1
    SWIFT_CONFIGURATION="release"
    ;;
  stage-founder)
    # The maintainer's daily-use founder edition: its own bundle identifier, data folder,
    # scheduled-break folder and executor lock. Other bundles never open its data.
    STAGE_ONLY=1
    ;;
  stage-founder-release)
    STAGE_ONLY=1
    SWIFT_CONFIGURATION="release"
    ;;
esac

# Bundles that carry the local plan CLI. A CLI inside a bundle reads that
# bundle's Info.plist, so the founder's copy plans the founder's calendar and
# never the standard edition's.
EMBED_PLAN_CLI=0
case "$MODE" in
  stage-scheduled-rest|stage-founder|stage-founder-release)
    EMBED_PLAN_CLI=1
    ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
if [[ "$MODE" == "stage-scheduled-rest" ]]; then
  DIST_DIR="$DIST_DIR/scheduled-rest"
elif [[ "$MODE" == "stage-release" ]]; then
  DIST_DIR="$DIST_DIR/release"
elif [[ "$MODE" == "stage-founder" ]]; then
  DIST_DIR="$DIST_DIR/founder"
elif [[ "$MODE" == "stage-founder-release" ]]; then
  DIST_DIR="$DIST_DIR/founder-release"
fi
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
if [[ "$MODE" == stage-founder* ]]; then
  APP_BUNDLE="$DIST_DIR/$APP_NAME Founder.app"
fi
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_EXECUTABLE="$APP_NAME"
if [[ "$MODE" == stage-founder* ]]; then
  # A distinct process name: ordinary run/verify select "Gentle Loop" by exact
  # name and must never terminate the founder's daily-use process.
  APP_EXECUTABLE="$APP_NAME Founder"
fi
APP_BINARY="$APP_MACOS/$APP_EXECUTABLE"
SOURCE_INFO_PLIST="$ROOT_DIR/Apps/GentleLoopMac/Support/Info.plist"
SOURCE_PRIVACY_MANIFEST="$ROOT_DIR/Apps/GentleLoopMac/Support/PrivacyInfo.xcprivacy"
RUNTIME_HEALTH_CHECK="$ROOT_DIR/script/verify_menu_bar_runtime.sh"
MODULE_CACHE="$ROOT_DIR/.build/module-cache"
SWIFTPM_CACHE="$ROOT_DIR/.build/swiftpm-cache"
SWIFTPM_CONFIG="$ROOT_DIR/.build/swiftpm-config"
SWIFTPM_SECURITY="$ROOT_DIR/.build/swiftpm-security"
# The packaged icon is generated on every staging from the same artwork code
# the running app draws, so no committed icon can drift from it.
ICON_WORK_DIR="$ROOT_DIR/.build/app-icon"
ICONSET_DIR="$ICON_WORK_DIR/AppIcon.iconset"
BUILT_APP_ICON="$ICON_WORK_DIR/AppIcon.icns"
ICONUTIL_COMMAND="${GL_LAUNCH_ICONUTIL_COMMAND:-/usr/bin/iconutil}"
FIXTURE_STORE="/private/tmp/gentle-loop-founder-preview"
SCHEDULE_FIXTURE_STORE="/private/tmp/gentle-loop-founder-schedule-preview"
REMINDER_FIXTURE_STORE="/private/tmp/gentle-loop-founder-reminder-preview"
REMINDER_PREVIEW_SECONDS="${GENTLE_LOOP_REMINDER_PREVIEW_SECONDS:-120}"
REMINDER_FIXTURE_PID=""
REMINDER_PREVIEW_STARTED_AT=""
REMINDER_CLEANUP_PID_FILE=""
APP_PID=""
BUILD_VERSION=""

# Relaunch-ordering seams. Regression tests source this file and override the
# commands, attempt counts, and poll interval. Production defaults resolve to
# the system tools explicitly, so shell builtins cannot bypass the test seam.
PGREP_COMMAND="${GL_LAUNCH_PGREP_COMMAND:-/usr/bin/pgrep}"
KILL_COMMAND="${GL_LAUNCH_KILL_COMMAND:-/bin/kill}"
PS_COMMAND="${GL_LAUNCH_PS_COMMAND:-/bin/ps}"
TERMINATION_MAX_ATTEMPTS="${GL_LAUNCH_TERMINATION_MAX_ATTEMPTS:-40}"
LAUNCH_MAX_ATTEMPTS="${GL_LAUNCH_MAX_ATTEMPTS:-20}"
POLL_INTERVAL_SECONDS="${GL_LAUNCH_POLL_INTERVAL_SECONDS:-0.25}"

derive_build_version() {
  local source_commit="$1"
  local build_count="$2"
  local major minor patch

  if ! [[ "$source_commit" =~ ^[0-9a-fA-F]{40}$ ]] \
    || ! [[ "$build_count" =~ ^[0-9]+$ ]]; then
    echo "Cannot derive bundle version from commit identity." >&2
    return 2
  fi

  major=$((build_count % 10000))
  if (( major == 0 )); then
    major=1
  fi
  minor=$((16#${source_commit:0:2} % 100))
  patch=$((16#${source_commit:2:2} % 100))
  printf '%d.%d.%d\n' "$major" "$minor" "$patch"
}

stamp_bundle_identity() {
  local info_plist="$1"
  local source_commit="$2"
  local build_version="$3"

  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleVersion $build_version" \
    "$info_plist"
  if /usr/libexec/PlistBuddy \
    -c "Print :GentleLoopSourceCommit" \
    "$info_plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy \
      -c "Set :GentleLoopSourceCommit $source_commit" \
      "$info_plist"
  else
    /usr/libexec/PlistBuddy \
      -c "Add :GentleLoopSourceCommit string $source_commit" \
      "$info_plist"
  fi
}

generate_app_icon() {
  local generator="$1"
  if [[ ! -x "$generator" ]]; then
    echo "Built icon generator not found: $generator" >&2
    return 4
  fi
  rm -rf "$ICON_WORK_DIR"
  mkdir -p "$ICON_WORK_DIR"
  "$generator" "$ICONSET_DIR"
  "$ICONUTIL_COMMAND" -c icns "$ICONSET_DIR" -o "$BUILT_APP_ICON"
  if [[ ! -s "$BUILT_APP_ICON" ]]; then
    echo "Generated application icon not found: $BUILT_APP_ICON" >&2
    return 4
  fi
}

same_name_pids() {
  local output status
  if output="$("$PGREP_COMMAND" -x "$APP_NAME")"; then
    printf '%s\n' "$output"
    return 0
  else
    status=$?
  fi
  if (( status == 1 )); then
    return 0
  fi
  echo "Unable to inspect existing Gentle Loop processes (pgrep exit $status)." >&2
  return "$status"
}

request_termination_of_existing_instances() {
  local pids pid
  pids="$(same_name_pids)" || return
  for pid in $pids; do
    "$KILL_COMMAND" -TERM "$pid" >/dev/null 2>&1 || true
    echo "Requested termination of Gentle Loop pid $pid."
  done
}

wait_for_existing_instances_to_exit() {
  local remaining attempts=0
  while true; do
    if ! remaining="$(same_name_pids)"; then
      echo "Refusing to stage or launch without a reliable process inventory." >&2
      return 8
    fi
    if [[ -z "$remaining" ]]; then
      return 0
    fi
    if (( attempts >= TERMINATION_MAX_ATTEMPTS )); then
      echo \
        "Gentle Loop pids $remaining are still running after a termination request." >&2
      echo \
        "Refusing to stage or launch while prior instances remain." >&2
      return 7
    fi
    attempts=$((attempts + 1))
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

staged_bundle_process_pids() {
  local process_rows resolved_binary=""
  if [[ -d "$APP_MACOS" ]]; then
    resolved_binary="$(cd "$APP_MACOS" && pwd -P)/$APP_NAME"
  fi
  process_rows="$("$PS_COMMAND" -axww -o pid=,command=)" || return
  while read -r pid command; do
    if [[ "$command" == "$APP_BINARY" \
      || "$command" == "$APP_BINARY "* ]]; then
      printf '%s\n' "$pid"
    elif [[ -n "$resolved_binary" \
      && ( "$command" == "$resolved_binary" \
        || "$command" == "$resolved_binary "* ) ]]; then
      printf '%s\n' "$pid"
    fi
  done <<<"$process_rows"
}

wait_for_staged_bundle_process() {
  local pids pid status attempts=0
  while true; do
    if pids="$(staged_bundle_process_pids)"; then
      :
    else
      status=$?
      echo "Unable to inspect the staged bundle process (ps exit $status)." >&2
      return "$status"
    fi
    if [[ -n "$pids" ]]; then
      pid="${pids%%$'\n'*}"
      APP_PID="$pid"
      return 0
    fi
    if (( attempts >= LAUNCH_MAX_ATTEMPTS )); then
      echo "No process for the staged bundle executable appeared:" >&2
      echo "  $APP_BINARY" >&2
      return 5
    fi
    attempts=$((attempts + 1))
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

open_live() {
  echo "Launching ordinary live mode: no UI fixture, seeded plan, or forced reminder."
  /usr/bin/open -n "$APP_BUNDLE"
}

reminder_fixture_process_pids() {
  local process_rows pid command resolved_binary=""
  if [[ -d "$APP_MACOS" ]]; then
    resolved_binary="$(cd "$APP_MACOS" && pwd -P)/$APP_NAME"
  fi
  process_rows="$("$PS_COMMAND" -axww -o pid=,command=)" || return
  while read -r pid command; do
    if [[ "$command" != "$APP_BINARY --gl-ui-testing "* \
      && ( -z "$resolved_binary" \
        || "$command" != "$resolved_binary --gl-ui-testing "* ) ]]; then
      continue
    fi
    if [[ "$command" == *" --gl-fixture reminder-transition "* \
      || "$command" == *" --gl-fixture rest-afternoon "* ]]; then
      printf '%s\n' "$pid"
    fi
  done <<<"$process_rows"
}

cleanup_reminder_fixture() {
  local running_pids pid
  if [[ -n "$REMINDER_FIXTURE_PID" ]]; then
    running_pids="$(staged_bundle_process_pids)" || return
  else
    running_pids="$(reminder_fixture_process_pids)" || return
  fi
  for pid in $running_pids; do
    if [[ -n "$REMINDER_FIXTURE_PID" && "$pid" != "$REMINDER_FIXTURE_PID" ]]; then
      continue
    fi
    "$KILL_COMMAND" -TERM "$pid" >/dev/null 2>&1 || true
    echo "Stopped reminder fixture pid $pid."
  done
}

begin_reminder_fixture_lifetime() {
  if ! [[ "$REMINDER_PREVIEW_SECONDS" =~ ^[1-9][0-9]*$ ]] \
    || (( REMINDER_PREVIEW_SECONDS > 300 )); then
    echo "GENTLE_LOOP_REMINDER_PREVIEW_SECONDS must be 1...300." >&2
    return 2
  fi
  REMINDER_PREVIEW_STARTED_AT="$(date +%s)"
  REMINDER_CLEANUP_PID_FILE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-reminder-pid.XXXXXX")"
  trap 'cleanup_reminder_fixture; exit 130' INT TERM
  (
    sleep "$REMINDER_PREVIEW_SECONDS"
    if [[ -s "$REMINDER_CLEANUP_PID_FILE" ]]; then
      REMINDER_FIXTURE_PID="$(<"$REMINDER_CLEANUP_PID_FILE")"
    fi
    cleanup_reminder_fixture
    rm -f "$REMINDER_CLEANUP_PID_FILE"
  ) &
}

schedule_reminder_fixture_cleanup() {
  local elapsed remaining
  REMINDER_FIXTURE_PID="$APP_PID"
  printf '%s\n' "$REMINDER_FIXTURE_PID" >"$REMINDER_CLEANUP_PID_FILE"
  elapsed=$(( $(date +%s) - REMINDER_PREVIEW_STARTED_AT ))
  remaining=$(( REMINDER_PREVIEW_SECONDS - elapsed ))
  if (( remaining <= 0 )); then
    cleanup_reminder_fixture
    echo "Reminder fixture reached its bounded lifetime during launch verification." >&2
    return 6
  fi
  (
    sleep "$remaining"
    cleanup_reminder_fixture
  ) &
  echo "Reminder fixture pid $REMINDER_FIXTURE_PID will terminate in ${remaining}s."
}

open_preview() {
  mkdir -p "$FIXTURE_STORE"
  /usr/bin/open -n "$APP_BUNDLE" --args \
    --gl-ui-testing \
    --gl-host today \
    --gl-fixture focus-afternoon \
    --gl-time 2026-07-26T21:18:00Z \
    --gl-time-zone America/Vancouver \
    --gl-appearance system \
    --gl-lifecycle active \
    --gl-continuous-scope 00000000-0000-0000-0000-0000000000f0 \
    --gl-continuous-time 100000 \
    --gl-temporary-store "$FIXTURE_STORE"
}

open_onboarding() {
  mkdir -p "$FIXTURE_STORE"
  /usr/bin/open -n "$APP_BUNDLE" --args \
    --gl-ui-testing \
    --gl-host onboarding \
    --gl-fixture focus-afternoon \
    --gl-time 2026-07-26T21:18:00Z \
    --gl-time-zone America/Vancouver \
    --gl-appearance system \
    --gl-lifecycle active \
    --gl-continuous-scope 00000000-0000-0000-0000-0000000000f0 \
    --gl-continuous-time 100000 \
    --gl-temporary-store "$FIXTURE_STORE"
}

open_schedule_preview() {
  mkdir -p "$SCHEDULE_FIXTURE_STORE"
  /usr/bin/open -n "$APP_BUNDLE" --args \
    --gl-ui-testing \
    --gl-host schedule \
    --gl-fixture focus-afternoon \
    --gl-time 2026-07-26T21:18:00Z \
    --gl-time-zone America/Vancouver \
    --gl-appearance system \
    --gl-lifecycle active \
    --gl-continuous-scope 00000000-0000-0000-0000-0000000000f0 \
    --gl-continuous-time 100000 \
    --gl-temporary-store "$SCHEDULE_FIXTURE_STORE"
}

# The Schedule review fixture is intentionally disposable. This exact mode
# starts a repeatable walkthrough from its documented seed; ordinary
# --schedule-preview deliberately keeps the same store for restart step 6.
open_fresh_schedule_preview() {
  rm -rf "$SCHEDULE_FIXTURE_STORE"
  open_schedule_preview
}

open_reminder_preview_at() {
  local reminder_time="$1"
  mkdir -p "$REMINDER_FIXTURE_STORE"
  /usr/bin/open -n "$APP_BUNDLE" --args \
    --gl-ui-testing \
    --gl-host schedule \
    --gl-fixture reminder-transition \
    --gl-time "$reminder_time" \
    --gl-time-zone UTC \
    --gl-appearance system \
    --gl-lifecycle active \
    --gl-continuous-scope 00000000-0000-0000-0000-0000000000f0 \
    --gl-continuous-time 100000 \
    --gl-temporary-store "$REMINDER_FIXTURE_STORE"
}

open_idle_reminder_preview() {
  rm -rf "$REMINDER_FIXTURE_STORE"
  mkdir -p "$REMINDER_FIXTURE_STORE"
  /usr/bin/open -n "$APP_BUNDLE" --args \
    --gl-ui-testing \
    --gl-host schedule \
    --gl-fixture rest-afternoon \
    --gl-time 2026-08-12T13:55:00Z \
    --gl-time-zone UTC \
    --gl-appearance system \
    --gl-lifecycle active \
    --gl-continuous-scope 00000000-0000-0000-0000-0000000000f0 \
    --gl-continuous-time 100000 \
    --gl-temporary-store "$REMINDER_FIXTURE_STORE"
}

open_reminder_preview() {
  open_reminder_preview_at 2026-08-12T13:55:00Z
}

open_reminder_transition_preview() {
  open_reminder_preview_at 2026-08-12T14:00:00Z
}

open_reminder_final_preview() {
  open_reminder_preview_at 2026-08-12T14:05:00Z
}

# The reminder review has its own disposable root. Normal --reminder-preview
# preserves it for restart inspection; the fresh mode starts at the documented
# T−5 heads-up state.
open_fresh_reminder_preview() {
  rm -rf "$REMINDER_FIXTURE_STORE"
  open_reminder_preview
}

print_evidence() {
  echo "Gentle Loop bundle: $APP_BUNDLE"
  echo "Source commit: $SOURCE_COMMIT"
  echo "Bundle build: $BUILD_VERSION"
  echo "Configuration: ${SWIFT_CONFIGURATION:-debug}"
}

verify_launch() {
  local status
  if wait_for_staged_bundle_process; then
    print_evidence
    echo "Launch verified: pid $APP_PID"
    return 0
  else
    status=$?
  fi
  if (( status != 5 )); then
    echo "Gentle Loop launch verification could not inspect processes." >&2
    return "$status"
  fi
  echo "Gentle Loop did not remain running after launch." >&2
  return 5
}

verify_runtime_health() {
  if "$RUNTIME_HEALTH_CHECK" "$APP_PID"; then
    return 0
  fi

  kill -TERM "$APP_PID" >/dev/null 2>&1 || true
  echo "Stopped the unhealthy Gentle Loop process." >&2
  return 6
}

launcher_main() {
  SOURCE_COMMIT="$(git -C "$ROOT_DIR" rev-parse HEAD)"
  # Builds made before this repository began were numbered up to the 700s.
  # Counting on from 1000 keeps every new build above them.
  BUILD_COUNT="$((1000 + $(git -C "$ROOT_DIR" rev-list --count HEAD)))"
  BUILD_VERSION="$(
    derive_build_version "$SOURCE_COMMIT" "$BUILD_COUNT"
  )"
  DIRTY_SOURCE="$(
    git -C "$ROOT_DIR" status --porcelain -- \
      Package.swift \
      Apps \
      Packages \
      script \
      tools/GentleLoopIconGenerator
  )"

  if [[ -n "$DIRTY_SOURCE" ]]; then
    echo "Refusing to stage a founder build from dirty app source:" >&2
    echo "$DIRTY_SOURCE" >&2
    echo "Commit the app-source changes, then run this command again." >&2
    exit 3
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
    "$SWIFTPM_SECURITY" \
    "$DIST_DIR"

  if (( STAGE_ONLY == 0 )); then
    # Ordered relaunch cleanup: request termination before the build so prior
    # instances get the whole build window to exit, then require them all to be
    # gone before the worktree bundle is staged or launched. Never overlap the
    # new instance with a stale same-name process from another bundle path.
    request_termination_of_existing_instances
  fi

  swift build \
    --disable-sandbox \
    --configuration "$SWIFT_CONFIGURATION" \
    --cache-path "$SWIFTPM_CACHE" \
    --config-path "$SWIFTPM_CONFIG" \
    --security-path "$SWIFTPM_SECURITY" \
    --product "$PRODUCT_NAME"
  swift build \
    --disable-sandbox \
    --configuration "$SWIFT_CONFIGURATION" \
    --cache-path "$SWIFTPM_CACHE" \
    --config-path "$SWIFTPM_CONFIG" \
    --security-path "$SWIFTPM_SECURITY" \
    --product "$ICON_GENERATOR_PRODUCT"
  BUILD_DIR="$(
    swift build \
      --disable-sandbox \
      --configuration "$SWIFT_CONFIGURATION" \
      --cache-path "$SWIFTPM_CACHE" \
      --config-path "$SWIFTPM_CONFIG" \
      --security-path "$SWIFTPM_SECURITY" \
      --show-bin-path
  )"
  BUILD_BINARY="$BUILD_DIR/$PRODUCT_NAME"
  BUILD_RESOURCE_BUNDLE="$BUILD_DIR/GentleLoop_GentleLoopMacUI.bundle"

  if [[ ! -x "$BUILD_BINARY" ]]; then
    echo "Built executable not found: $BUILD_BINARY" >&2
    exit 4
  fi
  if [[ ! -d "$BUILD_RESOURCE_BUNDLE" ]]; then
    echo "Built localization bundle not found: $BUILD_RESOURCE_BUNDLE" >&2
    exit 4
  fi
  generate_app_icon "$BUILD_DIR/$ICON_GENERATOR_PRODUCT"

  if (( STAGE_ONLY == 0 )); then
    wait_for_existing_instances_to_exit
  fi

  if (( STAGE_ONLY == 1 )) && [[ -e "$APP_BUNDLE" ]]; then
    echo "Refusing to overwrite an existing staging bundle in stage mode:" >&2
    echo "  $APP_BUNDLE" >&2
    exit 9
  fi

  rm -rf "$APP_BUNDLE"
  mkdir -p "$APP_MACOS" "$APP_RESOURCES"
  cp "$BUILD_BINARY" "$APP_BINARY"
  cp -R "$BUILD_RESOURCE_BUNDLE" "$APP_RESOURCES/"
  cp "$SOURCE_INFO_PLIST" "$APP_CONTENTS/Info.plist"
  stamp_bundle_identity \
    "$APP_CONTENTS/Info.plist" \
    "$SOURCE_COMMIT" \
    "$BUILD_VERSION"
  if (( EMBED_PLAN_CLI == 1 )); then
    swift build --disable-sandbox --configuration "$SWIFT_CONFIGURATION" --cache-path "$SWIFTPM_CACHE" \
      --config-path "$SWIFTPM_CONFIG" --security-path "$SWIFTPM_SECURITY" --product GentleLoopPlanCLI
    cp "$BUILD_DIR/GentleLoopPlanCLI" "$APP_MACOS/GentleLoopPlanCLI"
    chmod +x "$APP_MACOS/GentleLoopPlanCLI"
    codesign --force --sign - --timestamp=none "$APP_MACOS/GentleLoopPlanCLI"
  fi
  if [[ "$MODE" == "stage-scheduled-rest" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.gentleloop.mac.scheduled-rest-acceptance" "$APP_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName Gentle Loop · Scheduled Breaks" "$APP_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :GentleLoopIsolatedScheduledRestOnly bool true" "$APP_CONTENTS/Info.plist"
    "$BUILD_BINARY" --gl-new-scheduled-rest-calendar > "$APP_RESOURCES/ScheduledRestScope.txt"
    test -s "$APP_RESOURCES/ScheduledRestScope.txt"
  fi
  if [[ "$MODE" == stage-founder* ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.gentleloop.mac.founder" "$APP_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName Gentle Loop Founder" "$APP_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName Gentle Loop Founder" "$APP_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :GLDataEdition string founder" "$APP_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $APP_EXECUTABLE" "$APP_CONTENTS/Info.plist"
  fi
  cp "$SOURCE_PRIVACY_MANIFEST" "$APP_RESOURCES/PrivacyInfo.xcprivacy"
  cp "$BUILT_APP_ICON" "$APP_RESOURCES/AppIcon.icns"
  chmod +x "$APP_BINARY"

  codesign \
    --force \
    --sign - \
    --timestamp=none \
    "$APP_BUNDLE" >/dev/null

  if (( STAGE_ONLY == 1 )); then
    print_evidence
    echo "Staging-only mode: no Gentle Loop process was launched or terminated."
    exit 0
  fi

  case "$MODE" in
    run|--verify|verify)
      open_live
      verify_launch
      verify_runtime_health
      ;;
    preview|--preview)
      open_preview
      verify_launch
      verify_runtime_health
      ;;
    onboarding|--onboarding)
      open_onboarding
      verify_launch
      verify_runtime_health
      ;;
    schedule-preview|--schedule-preview)
      open_schedule_preview
      verify_launch
      verify_runtime_health
      ;;
    schedule-preview-fresh|--schedule-preview-fresh)
      open_fresh_schedule_preview
      verify_launch
      verify_runtime_health
      ;;
    reminder-preview|--reminder-preview)
      begin_reminder_fixture_lifetime
      open_reminder_preview
      verify_launch
      schedule_reminder_fixture_cleanup
      verify_runtime_health
      ;;
    reminder-preview-fresh|--reminder-preview-fresh)
      begin_reminder_fixture_lifetime
      open_fresh_reminder_preview
      verify_launch
      schedule_reminder_fixture_cleanup
      verify_runtime_health
      ;;
    reminder-preview-transition|--reminder-preview-transition)
      begin_reminder_fixture_lifetime
      open_reminder_transition_preview
      verify_launch
      schedule_reminder_fixture_cleanup
      verify_runtime_health
      ;;
    reminder-preview-final|--reminder-preview-final)
      begin_reminder_fixture_lifetime
      open_reminder_final_preview
      verify_launch
      schedule_reminder_fixture_cleanup
      verify_runtime_health
      ;;
    reminder-preview-idle|--reminder-preview-idle)
      begin_reminder_fixture_lifetime
      open_idle_reminder_preview
      verify_launch
      schedule_reminder_fixture_cleanup
      verify_runtime_health
      ;;
    --debug|debug)
      print_evidence
      lldb -- "$APP_BINARY"
      ;;
    --logs|logs)
      open_live
      verify_launch
      verify_runtime_health
      /usr/bin/log stream \
        --info \
        --style compact \
        --predicate "process == \"$APP_NAME\""
      ;;
    --telemetry|telemetry)
      open_live
      verify_launch
      verify_runtime_health
      /usr/bin/log stream \
        --info \
        --style compact \
        --predicate "subsystem == \"$BUNDLE_ID\""
      ;;
    *)
      echo "usage: $0 [run|stage|stage-release|stage-scheduled-rest|preview|onboarding|schedule-preview|reminder-preview|reminder-preview-transition|reminder-preview-final|reminder-preview-idle|--debug|--logs|--telemetry|--verify]" >&2
      exit 2
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  launcher_main
fi
