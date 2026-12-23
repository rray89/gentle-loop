#!/usr/bin/env bash
set -euo pipefail

APP_PID="${1:-}"
MAX_IDLE_CPU_PERCENT="${GL_MAX_IDLE_CPU_PERCENT:-5}"
MAX_IDLE_RSS_KB="${GL_MAX_IDLE_RSS_KB:-524288}"
RUNTIME_SAMPLE_COUNT="${GL_RUNTIME_SAMPLE_COUNT:-3}"
RUNTIME_SAMPLE_DELAY="${GL_RUNTIME_SAMPLE_DELAY:-1}"

if [[ ! "$APP_PID" =~ ^[0-9]+$ ]]; then
  echo "usage: $0 <pid>" >&2
  exit 2
fi

if ! LC_ALL=C awk -v value="$RUNTIME_SAMPLE_DELAY" '
  BEGIN {
    is_number = value ~ /^([0-9]+([.][0-9]*)?|[.][0-9]+)$/
    exit !(is_number && value >= 1)
  }
'; then
  echo \
    "GL_RUNTIME_SAMPLE_DELAY must be a number of at least 1 second." >&2
  exit 2
fi

if ! kill -0 "$APP_PID" >/dev/null 2>&1; then
  echo "Gentle Loop process is not running: pid $APP_PID" >&2
  exit 3
fi

high_cpu_samples=0
peak_cpu=0
peak_rss=0

time_value_seconds() {
  LC_ALL=C awk -v value="$1" '
    BEGIN {
      days = 0
      if (index(value, "-") != 0) {
        split(value, day_parts, "-")
        days = day_parts[1]
        value = day_parts[2]
      }

      part_count = split(value, time_parts, ":")
      if (part_count == 2) {
        seconds = (time_parts[1] * 60) + time_parts[2]
      } else if (part_count == 3) {
        seconds = (time_parts[1] * 3600) \
          + (time_parts[2] * 60) \
          + time_parts[3]
      } else {
        exit 1
      }

      printf "%.2f\n", (days * 86400) + seconds
    }
  '
}

if ! metrics="$(LC_ALL=C ps -p "$APP_PID" -o cputime=,etime=,rss=)"; then
  echo "Gentle Loop exited during runtime health verification." >&2
  exit 4
fi
read -r previous_cpu_time previous_elapsed_time rss_kb <<<"$metrics"
if [[ -z "${previous_cpu_time:-}" \
  || -z "${previous_elapsed_time:-}" \
  || -z "${rss_kb:-}" ]]; then
  echo "Gentle Loop runtime metrics were unavailable." >&2
  exit 4
fi
if ! previous_cpu_seconds="$(time_value_seconds "$previous_cpu_time")" \
  || ! previous_elapsed_seconds="$(time_value_seconds "$previous_elapsed_time")"; then
  echo "Gentle Loop runtime metrics were malformed." >&2
  exit 4
fi

for ((sample = 1; sample <= RUNTIME_SAMPLE_COUNT; sample += 1)); do
  sleep "$RUNTIME_SAMPLE_DELAY"
  if ! metrics="$(LC_ALL=C ps -p "$APP_PID" -o cputime=,etime=,rss=)"; then
    echo "Gentle Loop exited during runtime health verification." >&2
    exit 4
  fi

  read -r current_cpu_time current_elapsed_time rss_kb <<<"$metrics"
  if [[ -z "${current_cpu_time:-}" \
    || -z "${current_elapsed_time:-}" \
    || -z "${rss_kb:-}" ]]; then
    echo "Gentle Loop runtime metrics were unavailable." >&2
    exit 4
  fi
  if ! current_cpu_seconds="$(time_value_seconds "$current_cpu_time")" \
    || ! current_elapsed_seconds="$(time_value_seconds "$current_elapsed_time")"; then
    echo "Gentle Loop runtime metrics were malformed." >&2
    exit 4
  fi

  if cpu_percent="$(
    LC_ALL=C awk \
      -v previous="$previous_cpu_seconds" \
      -v current="$current_cpu_seconds" \
      -v previous_elapsed="$previous_elapsed_seconds" \
      -v current_elapsed="$current_elapsed_seconds" \
      'BEGIN {
        if (current < previous) {
          exit 10
        }
        interval = current_elapsed - previous_elapsed
        if (interval <= 0) {
          exit 11
        }
        printf "%.1f", ((current - previous) / interval) * 100
      }'
  )"; then
    :
  else
    metric_status=$?
    if [[ "$metric_status" -eq 10 ]]; then
      echo \
        "Gentle Loop CPU time was non-monotonic (possible PID reuse)." >&2
    else
      echo "Gentle Loop elapsed-time metrics were non-monotonic." >&2
    fi
    exit 4
  fi
  previous_cpu_seconds="$current_cpu_seconds"
  previous_elapsed_seconds="$current_elapsed_seconds"

  printf \
    'Runtime sample %d/%d: cpu=%s%% rss=%sKB\n' \
    "$sample" \
    "$RUNTIME_SAMPLE_COUNT" \
    "$cpu_percent" \
    "$rss_kb"

  if LC_ALL=C awk \
    -v value="$cpu_percent" \
    -v limit="$MAX_IDLE_CPU_PERCENT" \
    'BEGIN { exit !(value > limit) }'
  then
    high_cpu_samples=$((high_cpu_samples + 1))
  fi

  peak_cpu="$(
    LC_ALL=C awk \
      -v peak="$peak_cpu" \
      -v value="$cpu_percent" \
      'BEGIN { print (value > peak ? value : peak) }'
  )"
  if ((rss_kb > peak_rss)); then
    peak_rss="$rss_kb"
  fi
done

if ((high_cpu_samples == RUNTIME_SAMPLE_COUNT)); then
  echo \
    "Gentle Loop remained above ${MAX_IDLE_CPU_PERCENT}% CPU." \
    "Peak: ${peak_cpu}%." >&2
  exit 5
fi

if ((peak_rss > MAX_IDLE_RSS_KB)); then
  echo \
    "Gentle Loop exceeded ${MAX_IDLE_RSS_KB}KB resident memory." \
    "Peak: ${peak_rss}KB." >&2
  exit 6
fi

echo \
  "Runtime health verified: peak cpu=${peak_cpu}%," \
  "peak rss=${peak_rss}KB."
