#!/usr/bin/env bash
set -euo pipefail

[[ $# -eq 1 ]] || { printf 'Usage: %s <Harness.app>\n' "$0" >&2; exit 2; }
[[ -d "$1" ]] || { printf 'Harness app bundle not found: %s\n' "$1" >&2; exit 1; }
app="$(cd "$1" && pwd -P)"
executable="$app/Contents/MacOS/HarnessMac"
backend="$app/Contents/Resources/harness"
home=""
app_pid=""
backend_pid=""

[[ -x "$executable" && -x "$backend" && -x "$app/Contents/Resources/harness-hook" && -x "$app/Contents/Resources/harness-mcp-stdio" && -s "$app/Contents/Resources/ui/index.html" ]] || {
  printf 'The app bundle is missing an executable or a required backend/UI resource.\n' >&2
  exit 1
}

declared="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")"
version_pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?$'
[[ "$declared" =~ $version_pattern ]] || { printf 'Invalid macOS minimum in Info.plist: %s\n' "$declared" >&2; exit 1; }
for binary in "$executable" "$backend" "$app/Contents/Resources/harness-hook" "$app/Contents/Resources/harness-mcp-stdio"; do
  for arch in arm64 x86_64; do
    minimum="$(xcrun vtool -arch "$arch" -show-build "$binary" | awk '$1 == "minos" { print $2 }')"
    if ! [[ "$minimum" =~ $version_pattern ]] || ! awk -v minimum="$minimum" -v declared="$declared" 'BEGIN {
      split(minimum, required, ".")
      split(declared, advertised, ".")
      for (part = 1; part <= 3; part++) {
        if (required[part] + 0 > advertised[part] + 0) exit 1
        if (required[part] + 0 < advertised[part] + 0) exit 0
      }
    }'; then
      printf '%s (%s) requires macOS %s. The bundle declares %s.\n' "${binary##*/}" "$arch" "${minimum:-unknown}" "$declared" >&2
      exit 1
    fi
  done
done

scratch="$(mktemp -d "${TMPDIR:-/tmp}/harness-macos-package-check.XXXXXX")"
home="$scratch/home"

process_running() {
  local state
  if state="$(ps -o stat= -p "$1" 2>/dev/null)"; then
    :
  else
    state=""
  fi
  [[ -n "$state" && "$state" != *Z* ]]
}

wait_stopped() {
  local pid="$1"
  for ((attempt = 0; attempt < 50; attempt++)); do
    process_running "$pid" || return 0
    sleep 0.1
  done
  return 1
}

cleanup() {
  status=$?
  trap - EXIT
  if [[ -n "$app_pid" ]]; then
    if process_running "$app_pid"; then
      if ! kill -TERM "$app_pid" 2>/dev/null || ! wait_stopped "$app_pid"; then
        if ! kill -KILL "$app_pid" 2>/dev/null && process_running "$app_pid"; then status=1; fi
        status=1
      fi
    fi
    if wait "$app_pid"; then
      app_status=0
    else
      app_status=$?
    fi
    if [[ $status -eq 0 && $app_status -ne 0 ]]; then status=$app_status; fi
  fi
  if [[ -n "$backend_pid" ]] && process_running "$backend_pid"; then
    if backend_command="$(ps -o command= -p "$backend_pid" 2>/dev/null)"; then
      :
    else
      backend_command=""
    fi
    if [[ "$backend_command" == "$backend serve"* ]]; then
      if ! kill -TERM "$backend_pid" 2>/dev/null && process_running "$backend_pid"; then status=1; fi
      if ! wait_stopped "$backend_pid"; then
        if ! kill -KILL "$backend_pid" 2>/dev/null && process_running "$backend_pid"; then status=1; fi
      fi
    fi
    status=1
    printf 'Packaged backend process remained after the app exited.\n' >&2
  fi
  if [[ $status -eq 0 ]]; then
    rm -rf "$scratch"
  else
    printf 'macOS package check files retained at %s\n' "$scratch" >&2
  fi
  exit "$status"
}
trap cleanup EXIT

start_app() {
  env -u HARNESS_BIN -u HARNESS_SERVER_DIR HARNESS_HOME="$home" "$executable" \
    -harness.macos.onboarding.completed YES -harness.macos.server.mode localManaged > "$scratch/app.log" 2>&1 &
  app_pid=$!
  for ((attempt = 0; attempt < 100; attempt++)); do
    backend_pid="$(ps -axo pid=,ppid=,command= | awk -v parent="$app_pid" '$2 == parent && $0 ~ /\/Contents\/Resources\/harness serve/ && result == "" { result=$1 } END { print result }')"
    if [[ -n "$backend_pid" ]]; then
      lsof_status=0
      lsof -nP -a -p "$backend_pid" -iTCP -sTCP:LISTEN > "$scratch/listeners" 2>/dev/null || lsof_status=$?
      if [[ $lsof_status -gt 1 ]]; then
        printf 'lsof failed while checking the packaged backend listener.\n' >&2
        return 1
      fi
      port="$(awk '$8 == "TCP" { address=$9; sub(/^127\.0\.0\.1:/, "", address); if (address ~ /^[0-9]+$/ && result == "") result=address } END { print result }' "$scratch/listeners")"
      if [[ -n "$port" ]] && curl --noproxy '*' --connect-timeout 1 --max-time 2 --fail --silent "http://127.0.0.1:$port/api/health" > "$scratch/health.json"; then
        [[ -s "$scratch/health.json" ]]
        [[ -f "$home/harness.lock" && "$(cat "$home/harness.lock")" == "$backend_pid" ]] || {
          printf 'Packaged backend did not hold the expected profile lock.\n' >&2
          return 1
        }
        return 0
      fi
    fi
    process_running "$app_pid" || break
    sleep 0.1
  done

  cat "$scratch/app.log" >&2
  printf 'Packaged macOS app did not start its backend.\n' >&2
  return 1
}

start_app
instance_id="$(/usr/bin/plutil -extract instanceId raw -expect string -o - "$scratch/health.json")"
[[ -n "$instance_id" ]]
printf 'Packaged macOS backend answered /api/health with a fresh HARNESS_HOME.\n'
kill -KILL "$app_pid"
app_status=0
wait "$app_pid" 2>/dev/null || app_status=$?
app_pid=""
[[ $app_status -eq 137 ]] || { printf 'Expected SIGKILL to stop the packaged app, got exit %s.\n' "$app_status" >&2; exit 1; }
wait_stopped "$backend_pid" || { printf 'Packaged backend did not stop after the app was killed.\n' >&2; exit 1; }
backend_pid=""
[[ ! -e "$home/harness.lock" ]] || { printf 'Packaged backend left its profile lock after shutdown.\n' >&2; exit 1; }
curl_status=0
curl --noproxy '*' --connect-timeout 1 --max-time 2 --silent --output /dev/null "http://127.0.0.1:$port/api/health" || curl_status=$?
[[ $curl_status -eq 7 ]] || { printf 'Expected the packaged backend listener to close, got curl exit %s.\n' "$curl_status" >&2; exit 1; }
printf 'Packaged macOS backend stopped and closed its listener after the app was killed.\n'

start_app
restarted_instance_id="$(/usr/bin/plutil -extract instanceId raw -expect string -o - "$scratch/health.json")"
[[ "$instance_id" == "$restarted_instance_id" ]] || { printf 'Packaged backend instance ID changed after restart.\n' >&2; exit 1; }
printf 'Packaged macOS backend reopened the same HARNESS_HOME.\n'
