#!/bin/bash
# Uses the real Debug app from first-run setup to a break screen, on an empty
# throwaway folder, and fails when a step does not do what a person would see.
# It takes over the pointer and the screen, so it runs on CI, not on a Mac in use.
#
#   script/ui-check/run.sh <app bundle> <output folder>
set -uo pipefail

if [[ "${CI:-}" != true ]]; then
  echo "This check takes over the pointer and stops running copies of the app. Run it on CI." >&2
  exit 2
fi
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$1"
OUT="$2"
TOOLS="$(mktemp -d)"
ROOT="/private/tmp/gentle-loop-history-production-check-$(uuidgen)"
FAILED=0
APP_PID=""
DISPLAY_PID=""
mkdir -p "$OUT"

swiftc -O "$HERE/drive.swift" -o "$TOOLS/drive" || exit 1
clang -fobjc-arc -framework AppKit -framework CoreGraphics \
  "$HERE/second_display.m" -o "$TOOLS/second-display" || exit 1
drive() { "$TOOLS/drive" "$@"; }
drive ready || exit 1

shot() { screencapture -x "$OUT/$1.png"; }

# check <name for the pictures> <what a person expects> <command...>
check() {
  local name="$1" expected="$2"
  shift 2
  if "$@"; then
    echo "ok    $expected"
    shot "$name"
  else
    echo "FAIL  $expected"
    echo "- $expected" >> "$OUT/failures.txt"
    FAILED=1
    shot "$name-FAILED"
    drive tree "$APP_PID" > "$OUT/$name-FAILED.txt" 2>&1
    echo "::group::What was on screen"
    head -150 "$OUT/$name-FAILED.txt"
    echo "::endgroup::"
  fi
}

open_app() {
  open -n --env TZ="$ZONE" "$APP" --args --gl-history-production-check-root "$ROOT"
  for _ in $(seq 40); do
    APP_PID="$(pgrep -xn "Gentle Loop")" && return 0
    sleep 0.25
  done
  echo "The app did not start." >&2
  return 1
}
cleanup() {
  [[ -n "$DISPLAY_PID" ]] && kill "$DISPLAY_PID" 2>/dev/null
  [[ -n "$APP_PID" ]] && kill -KILL "$APP_PID" 2>/dev/null
  rm -rf "$TOOLS" "$ROOT" "$ROOT Scheduled Breaks"
}
trap cleanup EXIT

# A place where it is the middle of a workday now, so a block can start soon.
for ZONE in Asia/Bangkok Asia/Tokyo Pacific/Auckland Pacific/Honolulu America/Phoenix \
  America/New_York America/Sao_Paulo Europe/Berlin Asia/Dubai; do
  hour="$(TZ="$ZONE" date +%-H)"
  (( hour >= 10 && hour <= 15 )) && break
done
echo "The app runs in $ZONE, where it is $(TZ="$ZONE" date '+%a %H:%M')."

finish_setup() {
  drive click "$APP_PID" Continue || return 1
  # Weekend days are off by default; today may be one.
  drive click "$APP_PID" Saturday && drive click "$APP_PID" Sunday || return 1
  for _ in 1 2 3 4 5; do drive click "$APP_PID" Continue && sleep 0.5 || return 1; done
  drive click "$APP_PID" "Finish Setup" && drive has "$APP_PID" gl.nav.today 15
}
open_panel() { drive click "$APP_PID" gl.status-item && drive has "$APP_PID" gl.popover.root 5; }
close_panel() { drive click "$APP_PID" gl.status-item && drive gone "$APP_PID" gl.popover.root 5; }
add_block() {
  drive click "$APP_PID" gl.nav.schedule && drive has "$APP_PID" schedule.current-week.scroll 10 || return 1
  sleep 1
  drive add-block "$APP_PID" && drive click "$APP_PID" Focus && drive click "$APP_PID" Save && drive gone "$APP_PID" Save 5 &&
    drive has "$APP_PID" "schedule.current-week.block.*" 10
}
open_details() {
  drive click "$APP_PID" gl.nav.today && drive click "$APP_PID" "m3.timeline.planned-*" &&
    drive has "$APP_PID" "Recorded start*" 5
}
scroll_details_away() {
  drive scroll "$APP_PID" "m3.timeline.planned-*" -3 &&
    drive gone "$APP_PID" "Recorded start*" 3
}
start_from_card() {
  drive click "$APP_PID" gl.prompt.start && drive gone "$APP_PID" gl.prompt.root 3
}
after_kill() {
  kill -KILL "$APP_PID" && sleep 1 && open_app && drive has "$APP_PID" gl.nav.schedule 20 &&
    drive click "$APP_PID" gl.nav.schedule && drive has "$APP_PID" "schedule.current-week.block.*" 10
}
rest_now() {
  drive click "$APP_PID" gl.nav.today && drive click "$APP_PID" "Rest Now*" && drive covers "$APP_PID" 1
}
plug_in() { "$TOOLS/second-display" & DISPLAY_PID=$!; drive covers "$APP_PID" 2; }
unplug() { kill "$DISPLAY_PID"; wait "$DISPLAY_PID" 2>/dev/null; DISPLAY_PID=""; drive covers "$APP_PID" 1; }
end_rest() { drive click "$APP_PID" gl.break.focus-now && drive covers "$APP_PID" 0; }
# At once, so that the app is killed before it saves its first checkpoint.
kill_and_open() { kill -KILL "$APP_PID" && sleep 1 && open_app && drive has "$APP_PID" gl.nav.today 20; }
rest_killed() { rest_now && kill_and_open; }
open_again() { drive quit "$APP_PID" && open_app && drive has "$APP_PID" gl.nav.today 20; }
no_crash() { ! ls "$HOME/Library/Logs/DiagnosticReports" 2>/dev/null | grep "^Gentle Loop"; }

open_app || exit 1
check 01-setup "First-run setup reaches the main window" finish_setup
# Everything after setup needs the main window.
if (( FAILED == 0 )); then
  check 02-panel "A click on the menu-bar icon opens the panel" open_panel
  check 03-panel-closed "Another click closes it" close_panel
  drive click "$APP_PID" gl.nav.settings
  check 04-settings "Settings opens" drive has "$APP_PID" Appearance 10
  drive close "$APP_PID" Settings
  check 05-block "A Focus block added in Schedule appears there" add_block
  check 05a-details "A planned block in Today shows its details" open_details
  check 05b-details-scrolled "Scrolling Today closes them" scroll_details_away
  check 06-card "Its card appears when the block starts" drive has "$APP_PID" gl.prompt.start 480
  check 07-started "Start closes the card" start_from_card
  check 08-killed "After being killed the app opens with the same plan" after_kill
  check 09-rest "Rest Now covers the display" rest_now
  check 10-second-display "A display plugged in during a Rest is covered too" plug_in
  check 11-unplugged "Unplugging it leaves one break screen" unplug
  check 12-focus-now "Focus Now ends the break screen" end_rest
  check 13-focus-killed "Killed right after Focus Now, the app opens" kill_and_open
  check 14-rest-killed "Killed right after Rest Now, the app opens" rest_killed
  check 15-reopened "The app quits and opens again" open_again
fi
check 16-no-crash "No crash report" no_crash

log show --last 20m --info --style compact \
  --predicate 'subsystem == "com.gentleloop.mac"' > "$OUT/app-log.txt" 2>&1
grep -E '^[^ ]+ [^ ]+ E ' "$OUT/app-log.txt" | sed 's/^/logged error: /'
if (( FAILED )); then
  echo "::group::The end of the app's log"
  tail -80 "$OUT/app-log.txt"
  echo "::endgroup::"
fi
exit "$FAILED"
