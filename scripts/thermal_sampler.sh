#!/usr/bin/env bash
# thermal_sampler.sh - sample APU thermal/clock/power telemetry to CSV.
#
# Usage: ./thermal_sampler.sh [DURATION_SEC] [INTERVAL_SEC] [OUT_CSV]
#   DURATION_SEC  how long to sample              (default 120)
#   INTERVAL_SEC  seconds between samples         (default 1)
#   OUT_CSV       output path                     (default /tmp/thermal.csv)
#
# Columns: ts,iso,temp_c,sclk_mhz,power_w,busy_pct
# Note: pp_dpm_sclk reports the *active* state; a '*' marks the current one.
set -uo pipefail

DURATION="${1:-120}"
INTERVAL="${2:-1}"
OUT="${3:-/tmp/thermal.csv}"

DRM="/sys/class/drm/card0/device"
[ -d "$DRM" ] || DRM=$(ls -d /sys/class/drm/card*/device 2>/dev/null | head -1)

first_glob() {
  for f in $1; do [ -e "$f" ] && { printf '%s\n' "$f"; return 0; }; done
  return 1
}

HWMON=$(first_glob "$DRM/hwmon/hwmon*" || true)
TEMP=$(first_glob "$DRM/hwmon/hwmon*/temp1_input" || true)
SCLK="$DRM/pp_dpm_sclk"
POWER=$(first_glob "$DRM/hwmon/hwmon*/power1_input" || true)
BUSY="$DRM/gpu_busy_percent"

read_temp() {
  [ -n "$TEMP" ] && [ -r "$TEMP" ] || return 0
  local mc; mc=$(cat "$TEMP" 2>/dev/null | head -1)
  [ -n "$mc" ] && awk -v m="$mc" 'BEGIN{printf "%.1f", m/1000}'
}
read_sclk() {
  [ -r "$SCLK" ] || return 0
  awk '/\*/ {gsub(/[^0-9]/,"",$2); print $2; exit}' "$SCLK" 2>/dev/null
}
read_power() {
  [ -n "$POWER" ] && [ -r "$POWER" ] || return 0
  local uw; uw=$(cat "$POWER" 2>/dev/null | head -1)
  [ -n "$uw" ] && awk -v u="$uw" 'BEGIN{printf "%.1f", u/1000000}'
}
read_busy() { [ -r "$BUSY" ] && cat "$BUSY" 2>/dev/null | head -1; }

echo "ts,iso,temp_c,sclk_mhz,power_w,busy_pct" > "$OUT"
echo "sampling ${DURATION}s @ ${INTERVAL}s -> $OUT" >&2
echo "  temp=$TEMP" >&2
echo "  sclk=$SCLK" >&2
echo "  power=$POWER" >&2
echo "  busy=$BUSY" >&2

END=$(( $(date +%s) + DURATION ))
while [ "$(date +%s)" -lt "$END" ]; do
  printf '%s,%s,%s,%s,%s,%s\n' \
    "$(date +%s)" "$(date -Iseconds)" \
    "$(read_temp)" "$(read_sclk)" "$(read_power)" "$(read_busy)" >> "$OUT"
  sleep "$INTERVAL"
done
echo "done: $(($(wc -l < "$OUT") - 1)) samples in $OUT" >&2
