#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFIER="$ROOT_DIR/script/verify_menu_bar_runtime.sh"
FIXTURE_BIN="$ROOT_DIR/script/tests/fixtures/idle_process_metrics"

IDLE_STATE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-idle-runtime.XXXXXX")"
BUSY_STATE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-busy-runtime.XXXXXX")"
DELAYED_STATE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-delayed-runtime.XXXXXX")"
INVALID_DELAY_STATE="$(mktemp "${TMPDIR:-/tmp}/gentle-loop-invalid-delay-runtime.XXXXXX")"

/bin/sleep 30 &
APP_PID=$!

cleanup() {
  kill -TERM "$APP_PID" >/dev/null 2>&1 || true
  wait "$APP_PID" >/dev/null 2>&1 || true
  rm -f \
    "$IDLE_STATE" \
    "$BUSY_STATE" \
    "$DELAYED_STATE" \
    "$INVALID_DELAY_STATE"
}
trap cleanup EXIT

run_verifier() {
  local profile="$1"
  local state_file="$2"
  local sample_delay="${3:-1}"

  PATH="$FIXTURE_BIN:$PATH" \
    GL_RUNTIME_FIXTURE_PROFILE="$profile" \
    GL_RUNTIME_FIXTURE_STATE="$state_file" \
    GL_RUNTIME_SAMPLE_COUNT=3 \
    GL_RUNTIME_SAMPLE_DELAY="$sample_delay" \
    "$VERIFIER" "$APP_PID"
}

if output="$(run_verifier idle "$INVALID_DELAY_STATE" 0.5 2>&1)"; then
  printf '%s\n' "$output" >&2
  echo "Expected a sub-second sample delay to be rejected." >&2
  exit 1
else
  status=$?
fi
if [[ "$status" -ne 2 || "$output" != *"at least 1 second"* ]]; then
  printf '%s\n' "$output" >&2
  echo "Runtime verifier did not reject a sub-second delay with exit 2." >&2
  exit 1
fi

if ! output="$(run_verifier idle "$IDLE_STATE" 2>&1)"; then
  printf '%s\n' "$output" >&2
  echo "Expected an idle process to pass runtime health verification." >&2
  exit 1
fi

printf '%s\n' "$output"
if [[ "$output" != *"Runtime health verified"* ]]; then
  echo "Runtime verifier did not report success." >&2
  exit 1
fi

if output="$(run_verifier busy "$BUSY_STATE" 2>&1)"; then
  printf '%s\n' "$output" >&2
  echo "Expected sustained CPU growth to fail runtime health verification." >&2
  exit 1
else
  status=$?
fi
if [[ "$status" -ne 5 || "$output" != *"remained above"* ]]; then
  printf '%s\n' "$output" >&2
  echo "Runtime verifier did not reject sustained CPU growth with exit 5." >&2
  exit 1
fi

if ! output="$(run_verifier delayed "$DELAYED_STATE" 2>&1)"; then
  printf '%s\n' "$output" >&2
  echo "Expected measured elapsed time to prevent a false CPU alarm." >&2
  exit 1
fi

echo "Runtime verifier regression test passed."
