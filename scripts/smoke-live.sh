#!/bin/bash
set -euo pipefail

# Live post-install soak & health check for /Applications/Recalld.app.
# Catches ScreenCaptureKit / replayd CPU storms, hidden menu bar items (notch overflow),
# and runtime_status errors across multiple 5-second heartbeat ticks.

app="${1:-/Applications/Recalld.app}"
soak_seconds="${RECALLD_SMOKE_SECONDS:-15}"
max_recalld_cpu="${RECALLD_SMOKE_MAX_CPU:-35}"
max_replayd_cpu="${RECALLD_SMOKE_MAX_REPLAYD_CPU:-25}"
max_wm_cpu="${RECALLD_SMOKE_MAX_WM_CPU:-25}"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[[ -d "$app" ]] || fail "App bundle not found: $app"
codesign --verify --deep --strict "$app" || fail "Code signature check failed for $app"

pid=$(pgrep -f "$app/Contents/MacOS/Recalld" | head -n 1 || true)
[[ -n "$pid" ]] || fail "Recalld is not running from $app"
echo "Recalld running (PID $pid) from $app"

# 1. Verify menu bar status item is on-screen (x >= 0, not overflowed behind the MacBook notch)
pos=$(osascript -e 'tell application "System Events" to tell process "Recalld" to get position of menu bar item 1 of menu bar 2' 2>/dev/null || true)
if [[ -n "$pos" ]]; then
    x=$(printf '%s' "$pos" | awk -F',' '{gsub(/ /,"",$1); print $1}')
    echo "Menu bar item position: ($pos)"
    if [[ "$x" =~ ^-?[0-9]+$ ]] && (( x < 0 )); then
        fail "Menu bar item is off-screen / behind notch at ($pos)"
    fi
else
    echo "WARN: Could not query menu bar position via System Events (Accessibility may not be granted to shell)"
fi

# 2. Soak across multiple 5-second heartbeat ticks so any SCStream restart storm surfaces
echo "Soaking for ${soak_seconds}s across heartbeat ticks..."
sleep "$soak_seconds"

ps -p "$pid" >/dev/null 2>&1 || fail "Recalld (PID $pid) exited during soak"

check_cpu() {
    local name="$1"
    local target_pid="$2"
    local limit="$3"
    [[ -n "$target_pid" ]] || return 0
    local cpu
    cpu=$(ps -p "$target_pid" -o %cpu= 2>/dev/null | awk '{printf "%.1f", $1}')
    [[ -n "$cpu" ]] || return 0
    echo "  $name (PID $target_pid): ${cpu}% CPU (limit ${limit}%)"
    if awk -v c="$cpu" -v l="$limit" 'BEGIN { exit !(c > l) }'; then
        fail "$name CPU too high after soak: ${cpu}% > ${limit}%"
    fi
}

replayd_pid=$(pgrep -x replayd | head -n 1 || true)
wm_pid=$(pgrep -x WindowManager | head -n 1 || true)
check_cpu "Recalld" "$pid" "$max_recalld_cpu"
check_cpu "replayd" "$replayd_pid" "$max_replayd_cpu"
check_cpu "WindowManager" "$wm_pid" "$max_wm_cpu"

# 3. Verify doctor diagnostics (daemon running, DB intact, no stream restart storm)
helper="$app/Contents/Helpers/recalld"
doctor_json=$("$helper" doctor --json 2>/dev/null || true)
[[ -n "$doctor_json" ]] || fail "recalld doctor returned empty output"

python3 - "$doctor_json" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
diag = data.get("diagnostics", {})
cap = data.get("capture_state", {})
print(f"Doctor: daemon_running={data.get('daemon_running')} db_ok={diag.get('db_and_chunks_ok')} "
      f"disk={diag.get('disk_policy')} paused={cap.get('paused')} degraded={cap.get('degraded')} "
      f"last_error={cap.get('last_error')}")
errors = []
if not data.get("daemon_running"):
    errors.append("daemon_running is false")
if not diag.get("db_and_chunks_ok"):
    errors.append("db_and_chunks_ok is false")
if cap.get("last_error") == "visual_stream_restart_storm":
    errors.append("visual_stream_restart_storm tripped")
if errors:
    print("FAIL: " + "; ".join(errors), file=sys.stderr)
    sys.exit(1)
PY

echo "PASS: Live soak checks succeeded for $app"
