#!/usr/bin/env bash
set -euo pipefail

[[ $# -eq 1 && -f "$1" ]] || { printf 'Usage: %s <built-release.apk>\n' "$0" >&2; exit 2; }
command -v python3 >/dev/null
command -v keytool >/dev/null
command -v openssl >/dev/null

repo="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/harness-android-release-check.XXXXXX")"
trap 'printf "Android release check files retained at %s\n" "$scratch" >&2' EXIT
digest() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  else
    sha256sum "$1" | awk '{ print $1 }'
  fi
}

mkdir -p "$scratch/concurrent"
export HARNESS_ANDROID_SIGNING_DIR="$scratch/concurrent/android"
"$repo/scripts/android-release.sh" create-key > "$scratch/create-1.log" 2>&1 &
first_pid=$!
"$repo/scripts/android-release.sh" create-key > "$scratch/create-2.log" 2>&1 &
second_pid=$!
if wait "$first_pid"; then first_status=0; else first_status=$?; fi
if wait "$second_pid"; then second_status=0; else second_status=$?; fi
if ! { [[ $first_status -eq 0 && $second_status -ne 0 ]] || [[ $first_status -ne 0 && $second_status -eq 0 ]]; }; then
  printf 'Concurrent Android key creation did not have exactly one winner.\n' >&2
  exit 1
fi
[[ -f "$HARNESS_ANDROID_SIGNING_DIR/release.jks" && -f "$HARNESS_ANDROID_SIGNING_DIR/password" ]]

key_before="$(digest "$HARNESS_ANDROID_SIGNING_DIR/release.jks")"
password_before="$(digest "$HARNESS_ANDROID_SIGNING_DIR/password")"
if "$repo/scripts/android-release.sh" create-key > "$scratch/recreate.log" 2>&1; then
  printf 'Android key recreation unexpectedly succeeded.\n' >&2
  exit 1
fi
grep -q 'refusing to overwrite' "$scratch/recreate.log"
[[ "$key_before" == "$(digest "$HARNESS_ANDROID_SIGNING_DIR/release.jks")" ]]
[[ "$password_before" == "$(digest "$HARNESS_ANDROID_SIGNING_DIR/password")" ]]

mkdir -p "$scratch/signing"
export HARNESS_ANDROID_SIGNING_DIR="$scratch/concurrent/android"
"$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/harness-android-check.apk" > "$scratch/sign.log"
if command -v shasum >/dev/null 2>&1; then
  (cd "$scratch/signing" && shasum -a 256 -c harness-android-check.apk.sha256)
else
  (cd "$scratch/signing" && sha256sum -c harness-android-check.apk.sha256)
fi
"$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/recovery.apk" > "$scratch/recovery-sign.log"
recovery_digest="$(digest "$scratch/signing/recovery.apk")"
rm "$scratch/signing/recovery.apk.sha256"
mkdir "$scratch/signing/recovery.apk.lock"
printf '2147483647\n' > "$scratch/signing/recovery.apk.lock/pid"
if "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/recovery.apk" > "$scratch/stale-lock.log" 2>&1; then
  printf 'Checksum recovery unexpectedly ignored a stale signing lock.\n' >&2
  exit 1
fi
stale_pid="$(cat "$scratch/signing/recovery.apk.lock/pid")"
if kill -0 "$stale_pid" 2>/dev/null; then
  printf 'The simulated signing lock owner is still running.\n' >&2
  exit 1
fi
rm "$scratch/signing/recovery.apk.lock/pid"
rmdir "$scratch/signing/recovery.apk.lock"
"$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/recovery.apk" > "$scratch/recovery.log"
[[ "$recovery_digest" == "$(digest "$scratch/signing/recovery.apk")" ]]
[[ "$(awk '{ print $2 }' "$scratch/signing/recovery.apk.sha256")" == recovery.apk ]]
if command -v shasum >/dev/null 2>&1; then
  (cd "$scratch/signing" && shasum -a 256 -c recovery.apk.sha256)
else
  (cd "$scratch/signing" && sha256sum -c recovery.apk.sha256)
fi
recovered_checksum="$(digest "$scratch/signing/recovery.apk.sha256")"
if "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/recovery.apk" > "$scratch/existing-recovery-checksum.log" 2>&1; then
  printf 'Checksum recovery unexpectedly overwrote an existing checksum.\n' >&2
  exit 1
fi
[[ "$recovered_checksum" == "$(digest "$scratch/signing/recovery.apk.sha256")" ]]
printf 'invalid APK\n' > "$scratch/signing/corrupt.apk"
if "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/corrupt.apk" > "$scratch/corrupt-recovery.log" 2>&1; then
  printf 'Checksum recovery unexpectedly accepted a corrupt APK.\n' >&2
  exit 1
fi
[[ ! -e "$scratch/signing/corrupt.apk.sha256" ]]
HARNESS_ANDROID_SIGNING_DIR="$scratch/other-key" "$repo/scripts/android-release.sh" create-key > "$scratch/other-key.log" 2>&1
HARNESS_ANDROID_SIGNING_DIR="$scratch/other-key" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/mismatched.apk" > "$scratch/mismatched-sign.log"
rm "$scratch/signing/mismatched.apk.sha256"
mismatched_digest="$(digest "$scratch/signing/mismatched.apk")"
if "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/mismatched.apk" > "$scratch/mismatched-recovery.log" 2>&1; then
  printf 'Checksum recovery unexpectedly accepted an APK signed by another key.\n' >&2
  exit 1
fi
[[ ! -e "$scratch/signing/mismatched.apk.sha256" && "$mismatched_digest" == "$(digest "$scratch/signing/mismatched.apk")" ]]
if "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/harness-android-check.apk" > "$scratch/existing-apk.log" 2>&1; then
  printf 'Signing unexpectedly overwrote an existing APK.\n' >&2
  exit 1
fi
printf 'existing checksum\n' > "$scratch/signing/existing.apk.sha256"
if "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/existing.apk" > "$scratch/existing-checksum.log" 2>&1; then
  printf 'Signing unexpectedly overwrote an existing checksum.\n' >&2
  exit 1
fi
[[ ! -e "$scratch/signing/existing.apk" && "$(cat "$scratch/signing/existing.apk.sha256")" == 'existing checksum' ]]

if [[ -n "${ANDROID_HOME:-}${ANDROID_SDK_ROOT:-}" ]]; then
  sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT}}"
  real_apksigner=""
  for build_tools in "$sdk"/build-tools/*; do
    if [[ -x "$build_tools/apksigner" ]]; then real_apksigner="$build_tools/apksigner"; fi
  done
else
  if real_apksigner="$(command -v apksigner)"; then
    :
  else
    real_apksigner=""
  fi
fi
[[ -n "$real_apksigner" && -x "$real_apksigner" ]] || { printf 'Android SDK build-tools are required for verification failure coverage.\n' >&2; exit 1; }
mkdir -p "$scratch/fake-sdk/build-tools/99.0.0" "$scratch/failure"
printf '#!/usr/bin/env bash\nreal_apksigner=%q\n' "$real_apksigner" > "$scratch/fake-sdk/build-tools/99.0.0/apksigner"
cat >> "$scratch/fake-sdk/build-tools/99.0.0/apksigner" <<'SH'
set -euo pipefail
if [[ "$1" == sign ]]; then
  output=""
  previous=""
  for argument in "$@"; do
    if [[ "$previous" == --out ]]; then output="$argument"; fi
    previous="$argument"
  done
  "$real_apksigner" "$@"
  printf 'invalid signed APK\n' > "$output"
  exit 0
fi
exec "$real_apksigner" "$@"
SH
chmod +x "$scratch/fake-sdk/build-tools/99.0.0/apksigner"
ANDROID_HOME="$scratch/fake-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/failure/invalid.apk" > "$scratch/verify-failure.log" 2>&1 && {
  printf 'Android signing unexpectedly accepted an APK that failed verification.\n' >&2
  exit 1
}
[[ ! -e "$scratch/failure/invalid.apk" && ! -e "$scratch/failure/invalid.apk.sha256" ]]

"$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/concurrent.apk" > "$scratch/concurrent-sign-1.log" 2>&1 &
first_pid=$!
"$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/concurrent.apk" > "$scratch/concurrent-sign-2.log" 2>&1 &
second_pid=$!
if wait "$first_pid"; then first_status=0; else first_status=$?; fi
if wait "$second_pid"; then second_status=0; else second_status=$?; fi
if ! { [[ $first_status -eq 0 && $second_status -ne 0 ]] || [[ $first_status -ne 0 && $second_status -eq 0 ]]; }; then
  printf 'Concurrent signing to one output did not have exactly one winner.\n' >&2
  exit 1
fi
[[ -f "$scratch/signing/concurrent.apk" && -f "$scratch/signing/concurrent.apk.sha256" ]]
if command -v shasum >/dev/null 2>&1; then
  (cd "$scratch/signing" && shasum -a 256 -c concurrent.apk.sha256)
else
  (cd "$scratch/signing" && sha256sum -c concurrent.apk.sha256)
fi
rm -rf "$scratch"
trap - EXIT
printf 'Android release key creation, signing, interrupted-publication recovery, certificate, checksum, concurrency and refusal checks passed.\n'
