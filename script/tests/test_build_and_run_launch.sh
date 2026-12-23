#!/usr/bin/env bash
set -euo pipefail

# Deterministic behavior regression for the build_and_run.sh relaunch
# ordering: termination requests, the wait-for-exit gate, and exact
# staged-bundle process selection. Explicit command seams (pgrep, kill, ps)
# point at fixtures; no real process is signaled and no app is launched.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LAUNCHER="$ROOT_DIR/script/build_and_run.sh"
FIXTURE_BIN="$(mktemp -d "${TMPDIR:-/tmp}/gentle-loop-launch-fixtures.XXXXXX")"
PID_STATE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-launch-pids.XXXXXX")"
TERM_LOG="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-launch-terms.XXXXXX")"
PS_ROWS="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-launch-ps.XXXXXX")"
PS_STATUS="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-launch-ps-status.XXXXXX")"
PLIST_FIXTURE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-launch-info.XXXXXX")"

cleanup() {
  rm -rf "$FIXTURE_BIN"
  rm -f \
    "$PID_STATE" \
    "$TERM_LOG" \
    "$PS_ROWS" \
    "$PS_STATUS" \
    "$PLIST_FIXTURE"
}
trap cleanup EXIT

fail() {
  echo "Launcher regression failed: $*" >&2
  exit 1
}

cat >"$FIXTURE_BIN/pgrep" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$#" -eq 2 && "$1" == "-x" && "$2" == "Gentle Loop" ]]; then
  status="${GL_LAUNCH_PGREP_STATUS:-0}"
  if (( status != 0 )); then
    exit "$status"
  fi
  cat "${GL_LAUNCH_PID_STATE:?}"
  exit 0
fi
exec /usr/bin/pgrep "$@"
EOF

cat >"$FIXTURE_BIN/kill" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state_file="${GL_LAUNCH_PID_STATE:?}"
term_log="${GL_LAUNCH_TERM_LOG:?}"
if [[ "$1" == "-TERM" && -n "${2:-}" ]]; then
  printf '%s\n' "$2" >>"$term_log"
  if [[ -s "$state_file" ]]; then
    grep -vx "$2" "$state_file" >"$state_file.tmp" || true
    mv "$state_file.tmp" "$state_file"
  fi
  exit 0
fi
exec /bin/kill "$@"
EOF

cat >"$FIXTURE_BIN/ps" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case " $* " in
  *" -o pid=,command= "*)
    status="$(cat "${GL_LAUNCH_PS_STATUS:?}")"
    if (( status != 0 )); then
      exit "$status"
    fi
    cat "${GL_LAUNCH_PS_ROWS:?}"
    ;;
  *)
    exec /bin/ps "$@"
    ;;
esac
EOF

chmod +x "$FIXTURE_BIN"/pgrep "$FIXTURE_BIN"/kill "$FIXTURE_BIN"/ps

run_with_seams() {
  (
    export GL_LAUNCH_PID_STATE="$PID_STATE"
    export GL_LAUNCH_TERM_LOG="$TERM_LOG"
    export GL_LAUNCH_PS_ROWS="$PS_ROWS"
    export GL_LAUNCH_PS_STATUS="$PS_STATUS"
    export GL_LAUNCH_PGREP_STATUS="${GL_LAUNCH_PGREP_STATUS:-0}"
    export GL_LAUNCH_PGREP_COMMAND="$FIXTURE_BIN/pgrep"
    export GL_LAUNCH_KILL_COMMAND="$FIXTURE_BIN/kill"
    export GL_LAUNCH_PS_COMMAND="$FIXTURE_BIN/ps"
    export GL_LAUNCH_TERMINATION_MAX_ATTEMPTS=2
    export GL_LAUNCH_MAX_ATTEMPTS=2
    export GL_LAUNCH_POLL_INTERVAL_SECONDS=0
    source "$LAUNCHER"
    SOURCE_COMMIT="launch-fixture"
    APP_BINARY="/staged/Gentle Loop.app/Contents/MacOS/Gentle Loop"
    "$@"
  )
}

cleanup_recorded_reminder_fixture() {
  REMINDER_FIXTURE_PID=52010
  cleanup_reminder_fixture
}

verify_ps_failure_keeps_bounded_reminder_cleanup() {
  local status
  REMINDER_PREVIEW_SECONDS=1
  begin_reminder_fixture_lifetime
  if wait_for_staged_bundle_process >/dev/null 2>&1; then
    return 99
  else
    status=$?
  fi
  printf '%s\n' 0 >"$GL_LAUNCH_PS_STATUS"
  sleep 2
  [[ "$status" -eq 9 ]]
}

printf '%s\n' 0 >"$PS_STATUS"

# Every same-name pid receives one explicit TERM request, and a TERM removes
# the pid from the observed process table.
printf '%s\n' 53001 53002 >"$PID_STATE"
: >"$TERM_LOG"
run_with_seams request_termination_of_existing_instances >/dev/null
if [[ "$(sort -n "$TERM_LOG")" != $'53001\n53002' ]]; then
  fail "termination requests were not recorded for every same-name pid"
fi
if [[ -s "$PID_STATE" ]]; then
  fail "fixture TERM did not remove terminated pids from the process table"
fi

# A stubborn prior instance blocks staging: the wait fails with a clear
# refusal instead of overlapping a relaunch.
printf '%s\n' 53003 >"$PID_STATE"
if output="$(run_with_seams wait_for_existing_instances_to_exit 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "expected a stubborn prior instance to block staging"
else
  status=$?
fi
if [[ "$status" -ne 7 \
  || "$output" != *"53003"* \
  || "$output" != *"Refusing to stage or launch while prior instances remain."* ]]; then
  printf '%s\n' "$output" >&2
  fail "stubborn prior instance was not rejected with exit 7"
fi

# An empty same-name process table passes the wait.
: >"$PID_STATE"
if ! output="$(run_with_seams wait_for_existing_instances_to_exit 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "a clean process table should pass the termination wait"
fi

# Process-inventory failures fail closed instead of being mistaken for an
# empty process table that permits staging.
if output="$(GL_LAUNCH_PGREP_STATUS=2 run_with_seams wait_for_existing_instances_to_exit 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "a pgrep failure must block staging"
else
  status=$?
fi
if [[ "$status" -ne 8 \
  || "$output" != *"pgrep exit 2"* \
  || "$output" != *"without a reliable process inventory"* ]]; then
  printf '%s\n' "$output" >&2
  fail "pgrep failure was not rejected with exit 8"
fi

# Launch verification accepts only the exact staged bundle executable path
# and rejects same-name processes from other worktree bundle paths.
cat >"$PS_ROWS" <<'EOF'
  52001 /other/worktree/dist/Gentle Loop.app/Contents/MacOS/Gentle Loop
  52002 /staged/Gentle Loop.app/Contents/MacOS/Gentle Loop --fixture-argument
  52003 /other/worktree-2/dist/Gentle Loop.app/Contents/MacOS/Gentle Loop
  52004 /staged/Gentle Loop.app/Contents/MacOS/Gentle Loop Helper
EOF
if ! output="$(run_with_seams verify_launch 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "the exact staged bundle process should verify successfully"
fi
if [[ "$output" != *"Launch verified: pid 52002"* \
  || "$output" == *"pid 52001"* \
  || "$output" == *"pid 52003"* \
  || "$output" == *"pid 52004"* ]]; then
  printf '%s\n' "$output" >&2
  fail "verification must select only the exact staged bundle executable"
fi

# Stale same-name processes alone never satisfy launch verification.
cat >"$PS_ROWS" <<'EOF'
  52001 /other/worktree/dist/Gentle Loop.app/Contents/MacOS/Gentle Loop
EOF
if output="$(run_with_seams verify_launch 2>&1)"; then
  printf '%s\n' "$output" >&2
  fail "stale same-name processes must not satisfy launch verification"
else
  status=$?
fi
if [[ "$status" -ne 5 \
  || "$output" != *"did not remain running after launch"* ]]; then
  printf '%s\n' "$output" >&2
  fail "stale-only launch verification was not rejected with exit 5"
fi

# A ps inventory error propagates instead of being converted to "not
# launched." In reminder mode, the cleanup deadline is already active and
# terminates only the exact fixture after process inspection recovers.
: >"$TERM_LOG"
cat >"$PS_ROWS" <<'EOF'
  52011 /staged/Gentle Loop.app/Contents/MacOS/Gentle Loop --gl-ui-testing --gl-fixture reminder-transition --gl-time 2026-08-12T13:55:00Z
EOF
printf '%s\n' 9 >"$PS_STATUS"
if ! run_with_seams verify_ps_failure_keeps_bounded_reminder_cleanup; then
  fail "ps failure did not propagate while bounded cleanup remained active"
fi
if [[ "$(cat "$TERM_LOG")" != "52011" ]]; then
  fail "pre-armed reminder deadline did not clean up after ps failure"
fi
printf '%s\n' 0 >"$PS_STATUS"

# Reminder cleanup revalidates that the recorded PID still owns the exact
# staged executable path, so PID reuse cannot terminate an unrelated process.
: >"$TERM_LOG"
cat >"$PS_ROWS" <<'EOF'
  52010 /unrelated/process
EOF
run_with_seams cleanup_recorded_reminder_fixture >/dev/null
if [[ -s "$TERM_LOG" ]]; then
  fail "reminder cleanup must not signal a reused PID"
fi

cat >"$PS_ROWS" <<'EOF'
  52010 /staged/Gentle Loop.app/Contents/MacOS/Gentle Loop --gl-ui-testing
EOF
run_with_seams cleanup_recorded_reminder_fixture >/dev/null
if [[ "$(cat "$TERM_LOG")" != "52010" ]]; then
  fail "reminder cleanup did not terminate the exact fixture process"
fi

# Every staged debug bundle receives a valid build identity derived from its
# exact commit. This keeps LaunchServices from treating different worktree
# bundles as the same version and selecting an older path.
SOURCE_COMMIT_FIXTURE="7f00000000000000000000000000000000000000"
if ! build_version="$(
  run_with_seams derive_build_version "$SOURCE_COMMIT_FIXTURE" 124
)"; then
  fail "could not derive a staged bundle build version"
fi
if [[ "$build_version" != "124.27.0" ]]; then
  fail "unexpected staged bundle build version: $build_version"
fi

cp "$ROOT_DIR/Apps/GentleLoopMac/Support/Info.plist" "$PLIST_FIXTURE"
run_with_seams stamp_bundle_identity \
  "$PLIST_FIXTURE" \
  "$SOURCE_COMMIT_FIXTURE" \
  "$build_version"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST_FIXTURE")" \
  != "$build_version" ]]; then
  fail "staged plist did not receive the derived bundle version"
fi
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :GentleLoopSourceCommit' "$PLIST_FIXTURE")" \
  != "$SOURCE_COMMIT_FIXTURE" ]]; then
  fail "staged plist did not receive the exact source commit"
fi

# The packaged icon is regenerated into a clean work directory on every
# staging: stale output is discarded, and a missing generator or empty
# iconutil result fails the build instead of shipping without an icon.
ICON_FIXTURE="$FIXTURE_BIN/icon"
mkdir -p "$ICON_FIXTURE"
cat >"$ICON_FIXTURE/generator" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$1"
printf 'png' >"$1/icon_16x16.png"
EOF
cat >"$ICON_FIXTURE/iconutil" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "-c" && "$2" == "icns" && -d "$3" && "$4" == "-o" ]]
if [[ "${GL_ICON_FIXTURE_EMPTY:-0}" == "1" ]]; then
  : >"$5"
else
  printf 'icns' >"$5"
fi
EOF
chmod +x "$ICON_FIXTURE/generator" "$ICON_FIXTURE/iconutil"

generate_icon_into_fixture() {
  ICON_WORK_DIR="$ICON_FIXTURE/work"
  ICONSET_DIR="$ICON_WORK_DIR/AppIcon.iconset"
  BUILT_APP_ICON="$ICON_WORK_DIR/AppIcon.icns"
  generate_app_icon "$1"
}

mkdir -p "$ICON_FIXTURE/work"
printf 'stale' >"$ICON_FIXTURE/work/stale.icns"
if ! output="$(
  GL_LAUNCH_ICONUTIL_COMMAND="$ICON_FIXTURE/iconutil" \
    run_with_seams generate_icon_into_fixture "$ICON_FIXTURE/generator" 2>&1
)"; then
  printf '%s\n' "$output" >&2
  fail "icon generation should succeed with a working generator"
fi
if [[ "$(cat "$ICON_FIXTURE/work/AppIcon.icns")" != "icns" \
  || ! -f "$ICON_FIXTURE/work/AppIcon.iconset/icon_16x16.png" \
  || -e "$ICON_FIXTURE/work/stale.icns" ]]; then
  fail "icon generation did not produce a fresh iconset and icns"
fi

if output="$(
  GL_LAUNCH_ICONUTIL_COMMAND="$ICON_FIXTURE/iconutil" \
    run_with_seams generate_icon_into_fixture "$ICON_FIXTURE/missing" 2>&1
)"; then
  fail "a missing icon generator must fail staging"
else
  status=$?
fi
if [[ "$status" -ne 4 || "$output" != *"Built icon generator not found"* ]]; then
  printf '%s\n' "$output" >&2
  fail "missing icon generator was not rejected with exit 4"
fi

if output="$(
  GL_ICON_FIXTURE_EMPTY=1 GL_LAUNCH_ICONUTIL_COMMAND="$ICON_FIXTURE/iconutil" \
    run_with_seams generate_icon_into_fixture "$ICON_FIXTURE/generator" 2>&1
)"; then
  fail "an empty icns must fail staging"
else
  status=$?
fi
if [[ "$status" -ne 4 || "$output" != *"Generated application icon not found"* ]]; then
  printf '%s\n' "$output" >&2
  fail "empty icns was not rejected with exit 4"
fi

# The founder edition runs under a different process name, so the ordinary
# launcher's exact "Gentle Loop" selection can never terminate it.
founder_binary="$(bash -c 'source "$1" stage-founder; printf "%s" "$APP_BINARY"' _ "$LAUNCHER")"
standard_binary="$(bash -c 'source "$1" stage; printf "%s" "$APP_BINARY"' _ "$LAUNCHER")"
[[ "$founder_binary" == */"Gentle Loop Founder.app/Contents/MacOS/Gentle Loop Founder" ]] \
  || fail "founder bundle must use its own executable name: $founder_binary"
[[ "$standard_binary" == */"Gentle Loop.app/Contents/MacOS/Gentle Loop" ]] \
  || fail "standard bundle executable changed: $standard_binary"

# The founder bundle carries its own plan CLI, so an agent plans the founder's
# calendar; ordinary bundles do not carry one.
for mode in stage-founder stage-founder-release stage-scheduled-rest; do
  embeds="$(bash -c 'source "$1" "$2"; printf "%s" "$EMBED_PLAN_CLI"' _ "$LAUNCHER" "$mode")"
  [[ "$embeds" == 1 ]] || fail "$mode must embed the plan CLI"
done
for mode in stage stage-release; do
  embeds="$(bash -c 'source "$1" "$2"; printf "%s" "$EMBED_PLAN_CLI"' _ "$LAUNCHER" "$mode")"
  [[ "$embeds" == 0 ]] || fail "$mode must not embed the plan CLI"
done

echo "Launcher relaunch-ordering regression test passed."
