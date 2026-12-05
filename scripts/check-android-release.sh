#!/usr/bin/env bash
set -euo pipefail

[[ $# -eq 1 && -f "$1" ]] || { printf 'Usage: %s <built-release.apk>\n' "$0" >&2; exit 2; }
command -v python3 >/dev/null
real_keytool="$(command -v keytool)"
real_openssl="$(command -v openssl)"

repo="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/harness-android-release-check.XXXXXX")"
trap 'printf "Android release check files retained in a private temporary directory.\n" >&2' EXIT
digest() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  else
    sha256sum "$1" | awk '{ print $1 }'
  fi
}
report_concurrent_sign_failure() {
  local first_status="$1" second_status="$2" first_log="$3" second_log="$4" process log categories category
  printf 'Concurrent signing exit statuses: first=%s second=%s\n' "$first_status" "$second_status" >&2
  for process in first second; do
    if [[ "$process" == first ]]; then log="$first_log"; else log="$second_log"; fi
    if categories="$(awk '
      {
        line = tolower($0)
        if (line ~ /(^|[^[:alnum:]])killed([^[:alnum:]]|$)|terminated|signal[[:space:]]+9/) found[1] = 1
        if (line ~ /outofmemoryerror|out of memory|could not reserve enough space/) found[2] = 1
        if (line ~ /exception in thread|java\.[[:alnum:]_.]+exception|error occurred during initialization of vm/) found[3] = 1
        if (line ~ /another android signing operation is active or needs recovery/) found[4] = 1
        if (line ~ /refusing to overwrite apk or checksum/) found[5] = 1
        if (line ~ /apk signer certificate does not match the configured android release key/) found[6] = 1
        if (line ~ /permission denied|operation not permitted/) found[7] = 1
        if (line ~ /no space left on device|disk quota exceeded/) found[8] = 1
        if (line ~ /apksigner[^[:cntrl:]]*(failed|error)|failed to sign/) found[9] = 1
      }
      END {
        if (found[1]) print "process termination"
        if (found[2]) print "JVM memory failure"
        if (found[3]) print "JVM exception"
        if (found[4]) print "lock contention or recovery required"
        if (found[5]) print "output overwrite refusal"
        if (found[6]) print "signer certificate mismatch"
        if (found[7]) print "permission failure"
        if (found[8]) print "disk capacity failure"
        if (found[9]) print "apksigner failure"
        if (!found[1] && !found[2] && !found[3] && !found[4] && !found[5] && !found[6] && !found[7] && !found[8] && !found[9]) print "no allowlisted diagnostic matched"
      }
    ' "$log" 2>/dev/null)"; then
      :
    else
      categories='diagnostics could not be read'
    fi
    while IFS= read -r category; do
      printf 'Concurrent signing %s diagnostic: %s\n' "$process" "$category" >&2
    done <<< "$categories"
  done
}

mkdir -p "$scratch/concurrent"
printf 'Killed\nException in thread "main" java.lang.IllegalStateException: /private/test/password\njava.lang.OutOfMemoryError: Java heap space\n' > "$scratch/diagnostic-first.log"
printf 'Another Android signing operation is active or needs recovery: /Users/test/release.apk.lock\nPermission denied: /private/test/keystore\n' > "$scratch/diagnostic-second.log"
diagnostic_output="$(report_concurrent_sign_failure 137 1 "$scratch/diagnostic-first.log" "$scratch/diagnostic-second.log" 2>&1)"
expected_diagnostic_output="$(cat <<'EOF'
Concurrent signing exit statuses: first=137 second=1
Concurrent signing first diagnostic: process termination
Concurrent signing first diagnostic: JVM memory failure
Concurrent signing first diagnostic: JVM exception
Concurrent signing second diagnostic: lock contention or recovery required
Concurrent signing second diagnostic: permission failure
EOF
)"
[[ "$diagnostic_output" == "$expected_diagnostic_output" ]] || { printf 'Concurrent signing failure diagnostics did not match the safe allowlist output.\n' >&2; exit 1; }
missing_diagnostic_output="$(report_concurrent_sign_failure 1 1 "$scratch/diagnostic-missing.log" "$scratch/diagnostic-second.log" 2>&1)"
expected_missing_diagnostic_output="$(cat <<'EOF'
Concurrent signing exit statuses: first=1 second=1
Concurrent signing first diagnostic: diagnostics could not be read
Concurrent signing second diagnostic: lock contention or recovery required
Concurrent signing second diagnostic: permission failure
EOF
)"
[[ "$missing_diagnostic_output" == "$expected_missing_diagnostic_output" ]] || { printf 'Unreadable concurrency diagnostics did not report a safe read failure.\n' >&2; exit 1; }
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
mkdir -p "$scratch/format-sdk/build-tools/99.0.0"
cat > "$scratch/format-sdk/build-tools/99.0.0/apksigner" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" != verify ]]; then exec "$REAL_APKSIGNER" "$@"; fi
verification="$("$REAL_APKSIGNER" "$@")"
if [[ "${TEST_APKSIGNER_FORMAT:-}" == sdk-dev-repeat ]]; then
  verification="$(printf '%s\n' "$verification" | awk '
    {
      print
      line = $0
      if (line ~ /^Signer #[0-9]+ certificate SHA-256 digest: /) {
        sub(/^Signer #[0-9]+ /, "", line)
      } else if (line ~ /^Signer \(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\) certificate SHA-256 digest: /) {
        sub(/^Signer \(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\) /, "", line)
      } else {
        next
      }
      print "Signer (minSdkVersion=37, maxSdkVersion=100000) " line
    }
  ')"
fi
printf '%s\n' "$verification" | awk -v format="${TEST_APKSIGNER_FORMAT:-sdk}" '
  function emit_sdk(detail) {
    print "Signer (minSdkVersion=28, maxSdkVersion=35) " detail
  }
  function emit_v3(detail) {
    print "V3.0 Signer: " detail
  }
  function emit_legacy(detail) {
    print "Signer #1 " detail
  }
  function emit_digest(certificate_sha256) {
    if (format == "missing") return
    if (format == "stamp") {
      print "Source Stamp Signer certificate SHA-256 digest: " certificate_sha256
      return
    }
    if (format == "malformed") {
      emit_sdk("certificate SHA-256 digest: NOT-A-DIGEST")
      return
    }
    if (format == "v3-malformed") {
      emit_v3("certificate SHA-256 digest: NOT-A-DIGEST")
      return
    }
    if (format == "v3-bare") {
      emit_v3("SHA-256 digest: " certificate_sha256)
      return
    }
    if (format == "mixed-malformed") {
      emit_sdk("certificate SHA-256 digest: " certificate_sha256)
      emit_sdk("certificate SHA-256 digest: " certificate_sha256 " certificate DN: CN=Harness Android Release")
      return
    }
    if (format == "bare") {
      emit_sdk("SHA-256 digest: " certificate_sha256)
      return
    }
    if (format == "mixed-bare") {
      emit_sdk("certificate SHA-256 digest: " certificate_sha256)
      emit_sdk("SHA-256 digest: " certificate_sha256)
      return
    }
    if (format == "bare-legacy") {
      print "Signer #1 SHA-256 digest: " certificate_sha256
      return
    }
    if (format == "mixed-bare-legacy") {
      emit_sdk("certificate SHA-256 digest: " certificate_sha256)
      print "Signer #2 SHA-256 digest: " certificate_sha256
      return
    }
    if (format == "different") {
      emit_sdk("certificate SHA-256 digest: " certificate_sha256)
      print "Signer #2 certificate SHA-256 digest: 0000000000000000000000000000000000000000000000000000000000000000"
      return
    }
    if (format == "v3-different") {
      emit_v3("certificate SHA-256 digest: " certificate_sha256)
      emit_sdk("certificate SHA-256 digest: 0000000000000000000000000000000000000000000000000000000000000000")
      return
    }
    if (format == "v3-unknown-only") {
      print "V3.1 Signer: certificate SHA-256 digest: " certificate_sha256
      return
    }
    if (format == "v3-unknown-mixed") {
      emit_v3("certificate SHA-256 digest: " certificate_sha256)
      print "V3.1 Signer: certificate SHA-256 digest: " certificate_sha256
      return
    }
    if (format == "v3-repeat") {
      emit_v3("certificate SHA-256 digest: " certificate_sha256)
      emit_sdk("certificate SHA-256 digest: " certificate_sha256)
      emit_legacy("certificate SHA-256 digest: " certificate_sha256)
      return
    }
    if (format == "v3") {
      emit_v3("certificate SHA-256 digest: " certificate_sha256)
      return
    }
    if (format == "legacy") emit_legacy("certificate SHA-256 digest: " certificate_sha256)
    else emit_sdk("certificate SHA-256 digest: " certificate_sha256)
    if (format == "sdk-dev-repeat") {
      print "Signer (minSdkVersion=36 (dev release=true), maxSdkVersion=36) certificate SHA-256 digest: " certificate_sha256
      print "Signer (minSdkVersion=37, maxSdkVersion=100000) certificate SHA-256 digest: " certificate_sha256
    }
  }
  /^Signer #[0-9]+ (certificate |key |public key )/ {
    detail = $0
    sub(/^Signer #[0-9]+ /, "", detail)
  }
  /^V3\.0 Signer: / {
    detail = $0
    sub(/^V3\.0 Signer: /, "", detail)
  }
  /^Signer \(minSdkVersion=/ {
    detail = $0
    if (detail !~ /^Signer \(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\) /) {
      print
      next
    }
    sub(/^Signer \(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\) /, "", detail)
  }
  /^(Signer #[0-9]+ (certificate |key |public key )|Signer \(minSdkVersion=|V3\.0 Signer: )/ {
    if (detail ~ /^certificate SHA-256/) {
      if (detail !~ /^certificate SHA-256 digest: /) {
        if (format == "legacy") emit_legacy(detail)
        else if (format == "v3" || format == "v3-repeat" || format == "v3-different" || format == "v3-unknown-mixed") emit_v3(detail)
        else emit_sdk(detail)
        next
      }
      certificate_sha256 = detail
      sub(/^certificate SHA-256 digest: /, "", certificate_sha256)
      certificate_key = tolower(certificate_sha256)
      if (!(certificate_key in seen_certificates)) {
        seen_certificates[certificate_key] = 1
        certificates[++certificate_count] = certificate_sha256
      }
      next
    }
    if (format == "legacy") emit_legacy(detail)
    else if (format == "v3" || format == "v3-repeat" || format == "v3-different" || format == "v3-unknown-mixed") emit_v3(detail)
    else emit_sdk(detail)
    next
  }
  END {
    for (certificate_index = 1; certificate_index <= certificate_count; certificate_index++) {
      emit_digest(certificates[certificate_index])
    }
  }
  { print }
'
SH
chmod +x "$scratch/format-sdk/build-tools/99.0.0/apksigner"
mkdir -p "$scratch/version-tools"
cat > "$scratch/version-tools/apksigner" <<'SH'
#!/usr/bin/env bash
if [[ "$#" -eq 1 && "$1" == --version ]]; then
  printf '%s\n' 'Picked up JAVA_TOOL_OPTIONS: SAFE_ANDROID_DIAGNOSTIC_MARKER' 'apksigner 9.8'
  printf '%s\n' 'PRIVATE_VERSION_STDERR_SENTINEL' >&2
  exit 0
fi
if [[ "$1" == verify ]]; then
  printf '%s\n' 'Picked up JAVA_TOOL_OPTIONS: SAFE_ANDROID_DIAGNOSTIC_MARKER'
fi
exec "$REAL_APKSIGNER" "$@"
SH
cat > "$scratch/version-tools/openssl" <<'SH'
#!/usr/bin/env bash
if [[ "$#" -eq 1 && "$1" == version ]]; then
  printf '%s\n' 'OpenSSL 3.3.6 SAFE_ANDROID_DIAGNOSTIC_MARKER'
  printf '%s\n' 'PRIVATE_VERSION_STDERR_SENTINEL' >&2
  exit 0
fi
exec "$REAL_OPENSSL" "$@"
SH
cat > "$scratch/version-tools/keytool" <<'SH'
#!/usr/bin/env bash
if [[ "$#" -eq 1 && "$1" == -J-version ]]; then
  printf '%s\n' 'Picked up JAVA_TOOL_OPTIONS: SAFE_ANDROID_DIAGNOSTIC_MARKER' 'openjdk version "21.0.8" 2025-07-15' >&2
  exit 0
fi
exec "$REAL_KEYTOOL" "$@"
SH
chmod +x "$scratch/version-tools/apksigner" "$scratch/version-tools/openssl" "$scratch/version-tools/keytool"
if PATH="$scratch/version-tools:$PATH" ANDROID_HOME="" ANDROID_SDK_ROOT="" REAL_APKSIGNER="$real_apksigner" REAL_OPENSSL="$real_openssl" REAL_KEYTOOL="$real_keytool" "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/mismatched.apk" > "$scratch/mismatched-recovery.log" 2>&1; then
  printf 'Checksum recovery unexpectedly accepted an APK signed by another key.\n' >&2
  exit 1
fi
grep -q 'APK signer certificate does not match the configured Android release key' "$scratch/mismatched-recovery.log"
grep -q 'apksigner=9.8; OpenSSL=3.3.6; JDK=21.0.8' "$scratch/mismatched-recovery.log"
grep -Eq '^(Signer (#1|\(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\))|V3\.0 Signer:) certificate DN: CN=Harness Android Release$' "$scratch/mismatched-recovery.log"
if grep -Eq 'SAFE_ANDROID_DIAGNOSTIC_MARKER|PRIVATE_VERSION_STDERR_SENTINEL' "$scratch/mismatched-recovery.log"; then
  printf 'Android signing diagnostics included filtered tool output.\n' >&2
  exit 1
fi
[[ ! -e "$scratch/signing/mismatched.apk.sha256" && "$mismatched_digest" == "$(digest "$scratch/signing/mismatched.apk")" ]]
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

export REAL_APKSIGNER="$real_apksigner"
export TEST_APKSIGNER_FORMAT=sdk
ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/sdk-format.apk" > "$scratch/sdk-format.log"
grep -q '^Signer (minSdkVersion=28, maxSdkVersion=35) certificate SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/sdk-format.log"
grep -q '^Signer (minSdkVersion=28, maxSdkVersion=35) key algorithm: RSA$' "$scratch/sdk-format.log"
grep -q '^Signer (minSdkVersion=28, maxSdkVersion=35) public key SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/sdk-format.log"
TEST_APKSIGNER_FORMAT=legacy ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/legacy-format.apk" > "$scratch/legacy-format.log"
grep -q '^Signer #1 certificate SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/legacy-format.log"
grep -q '^Signer #1 key algorithm: RSA$' "$scratch/legacy-format.log"
TEST_APKSIGNER_FORMAT=sdk-dev-repeat ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/sdk-dev-repeat.apk" > "$scratch/sdk-dev-repeat.log"
grep -q '^Signer (minSdkVersion=36 (dev release=true), maxSdkVersion=36) certificate SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/sdk-dev-repeat.log"
[[ "$(grep -c 'certificate SHA-256 digest:' "$scratch/sdk-dev-repeat.log")" -eq 3 ]]
TEST_APKSIGNER_FORMAT=v3 ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/v3-format.apk" > "$scratch/v3-format.log"
grep -q '^V3[.]0 Signer: certificate DN: CN=Harness Android Release$' "$scratch/v3-format.log"
grep -q '^V3[.]0 Signer: certificate SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/v3-format.log"
grep -q '^V3[.]0 Signer: key algorithm: RSA$' "$scratch/v3-format.log"
grep -q '^V3[.]0 Signer: public key SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/v3-format.log"
TEST_APKSIGNER_FORMAT=v3-repeat ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/v3-repeat.apk" > "$scratch/v3-repeat.log"
[[ "$(grep -c 'certificate SHA-256 digest:' "$scratch/v3-repeat.log")" -eq 3 ]]
grep -q '^V3[.]0 Signer: certificate SHA-256 digest: [0-9a-f]\{64\}$' "$scratch/v3-repeat.log"
TEST_APKSIGNER_FORMAT=v3 ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/mismatched.apk" > "$scratch/v3-mismatch-diagnostics.log" 2>&1 && {
  printf 'Checksum recovery unexpectedly accepted a V3.0-formatted APK signed by another key.\n' >&2
  exit 1
}
grep -q '^V3[.]0 Signer: certificate DN: CN=Harness Android Release$' "$scratch/v3-mismatch-diagnostics.log"
grep -q '^V3[.]0 Signer: certificate SHA-256 digest:' "$scratch/v3-mismatch-diagnostics.log"
for format in different v3-different v3-malformed v3-bare v3-unknown-only v3-unknown-mixed missing malformed mixed-malformed bare mixed-bare bare-legacy mixed-bare-legacy stamp; do
  if TEST_APKSIGNER_FORMAT="$format" ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/rejected-$format.apk" > "$scratch/rejected-$format.log" 2>&1; then
    printf 'Android signing unexpectedly accepted %s certificate output.\n' "$format" >&2
    exit 1
  fi
  [[ ! -e "$scratch/signing/rejected-$format.apk" && ! -e "$scratch/signing/rejected-$format.apk.sha256" ]]
done
if TEST_APKSIGNER_FORMAT=sdk ANDROID_HOME="$scratch/format-sdk" ANDROID_SDK_ROOT="" "$repo/scripts/android-release.sh" recover-checksum "$scratch/signing/mismatched.apk" > "$scratch/sdk-mismatch-diagnostics.log" 2>&1; then
  printf 'Checksum recovery unexpectedly accepted an SDK-formatted APK signed by another key.\n' >&2
  exit 1
fi
grep -q '^Signer (minSdkVersion=28, maxSdkVersion=35) certificate DN:' "$scratch/sdk-mismatch-diagnostics.log"
grep -q '^Signer (minSdkVersion=28, maxSdkVersion=35) certificate SHA-256 digest:' "$scratch/sdk-mismatch-diagnostics.log"
[[ ! -e "$scratch/signing/mismatched.apk.sha256" ]]

"$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/concurrent.apk" > "$scratch/concurrent-sign-1.log" 2>&1 &
first_pid=$!
"$repo/scripts/android-release.sh" sign "$1" "$scratch/signing/concurrent.apk" > "$scratch/concurrent-sign-2.log" 2>&1 &
second_pid=$!
if wait "$first_pid"; then first_status=0; else first_status=$?; fi
if wait "$second_pid"; then second_status=0; else second_status=$?; fi
if ! { [[ $first_status -eq 0 && $second_status -ne 0 ]] || [[ $first_status -ne 0 && $second_status -eq 0 ]]; }; then
  printf 'Concurrent signing to one output did not have exactly one winner.\n' >&2
  report_concurrent_sign_failure "$first_status" "$second_status" "$scratch/concurrent-sign-1.log" "$scratch/concurrent-sign-2.log"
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
