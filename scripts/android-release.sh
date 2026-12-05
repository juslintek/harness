#!/usr/bin/env bash
set -euo pipefail

signing_dir="${HARNESS_ANDROID_SIGNING_DIR:-$HOME/.config/harness/signing/android}"
keystore="$signing_dir/release.jks"
password_file="$signing_dir/password"
alias="harness-release"

usage() {
  printf 'Usage: %s create-key | sign <unsigned.apk> [signed.apk] | recover-checksum <signed.apk>\n' "$0" >&2
  exit 2
}

report_certificate_mismatch() {
  local apksigner_output openssl_output jdk_output apksigner_version openssl_version jdk_version diagnostic_public diagnostic_preview diagnostic_truncated
  if apksigner_output="$("$apksigner" --version 2>/dev/null)"; then
    apksigner_version="$(printf '%s\n' "$apksigner_output" | awk '/^([0-9]+([.][0-9]+)*([+-][A-Za-z0-9._-]+)?|apksigner[[:space:]]+[0-9]+([.][0-9]+)*([+-][A-Za-z0-9._-]+)?)$/ { print $NF; exit }')"
  else
    apksigner_version=""
  fi
  if openssl_output="$(openssl version 2>/dev/null)"; then
    openssl_version="$(printf '%s\n' "$openssl_output" | awk '/^(OpenSSL|LibreSSL)[[:space:]]+[0-9][0-9A-Za-z.+_-]*/ { print $2; exit }')"
  else
    openssl_version=""
  fi
  if jdk_output="$(keytool -J-version 2>&1)"; then
    jdk_version="$(printf '%s\n' "$jdk_output" | awk '/^(openjdk|java) version "[0-9][0-9A-Za-z.+_-]*"/ { version = $3; gsub(/"/, "", version); print version; exit }')"
  else
    jdk_version=""
  fi
  apksigner_version="${apksigner_version:-unavailable}"
  openssl_version="${openssl_version:-unavailable}"
  jdk_version="${jdk_version:-unavailable}"
  printf 'APK signer certificate does not match the configured Android release key (expected length=%s value=%q, found length=%s value=%q).\n' "${#expected}" "$expected" "${#actual}" "$actual" >&2
  printf 'Android signing tool versions: apksigner=%s; OpenSSL=%s; JDK=%s\n' "$apksigner_version" "$openssl_version" "$jdk_version" >&2
  printf '%s\n' "$verification" | awk '/^(Signer (#[0-9]+|\(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\))|V3\.0 Signer:) (certificate (DN|SHA-256 digest|SHA-1 digest|MD5 digest):|key algorithm:|public key SHA-256 digest:)/ { print }' >&2
  diagnostic_public="$(printf '%s\n' "$verification" | awk '!/^(Picked up _JAVA_OPTIONS:|Picked up JAVA_TOOL_OPTIONS:|NOTE: Picked up JDK_JAVA_OPTIONS:)/')"
  diagnostic_preview="${diagnostic_public:0:1024}"
  diagnostic_truncated=0
  if (( ${#diagnostic_public} > 1024 )); then diagnostic_truncated=1; fi
  printf 'apksigner verify stdout (shell-escaped): %q' "$diagnostic_preview" >&2
  if (( diagnostic_truncated )); then printf '... [truncated]\n' >&2; else printf '\n' >&2; fi
}

app_signer_sha256() {
  printf '%s\n' "$1" | awk '
    function add_digest(value) {
      if (length(value) != 64 || tolower(value) ~ /[^0-9a-f]/) {
        invalid = 1
        return
      }
      value = tolower(value)
      if (seen && value != expected) invalid = 1
      expected = value
      seen = 1
    }
    /^Signer #[0-9]+ (certificate |key |public key )/ {
      line = $0
      sub(/^Signer #[0-9]+ /, "", line)
    }
    /^V3\.0 Signer: / {
      line = $0
      sub(/^V3\.0 Signer: /, "", line)
    }
    /^Signer \(minSdkVersion=/ {
      line = $0
      if (line !~ /^Signer \(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\) /) {
        invalid = 1
        next
      }
      sub(/^Signer \(minSdkVersion=[0-9]+( \(dev release=true\))?, maxSdkVersion=[0-9]+\) /, "", line)
    }
    /^Signer #[0-9]+ SHA-256 digest/ {
      invalid = 1
    }
    /^V[0-9]+(\.[0-9]+)* Signer:/ && $0 !~ /^V3\.0 Signer: / {
      invalid = 1
    }
    /^(Signer #[0-9]+ (certificate |key |public key )|Signer \(minSdkVersion=|V3\.0 Signer: )/ {
      if (line ~ /^certificate SHA-256/) {
        if (line !~ /^certificate SHA-256 digest: /) {
          invalid = 1
          next
        }
        sub(/^certificate SHA-256 digest: /, "", line)
        add_digest(line)
      } else if (line ~ /^SHA-256 digest/) {
        invalid = 1
      }
    }
    END {
      if (!seen || invalid) exit 1
      print expected
    }
  '
}

[[ $# -ge 1 ]] || usage

case "$1" in
  create-key)
    [[ $# -eq 1 ]] || usage
    command -v keytool >/dev/null
    command -v openssl >/dev/null
    command -v python3 >/dev/null
    signing_parent="$(dirname "$signing_dir")"
    umask 077
    mkdir -p "$signing_parent"
    [[ ! -e "$signing_dir" ]] || { printf 'Android signing key already exists; refusing to overwrite it.\n' >&2; exit 1; }
    lock_file="$signing_parent/.android-release-key.lock"
    if ! python3 -c 'import os,sys; fd=os.open(sys.argv[1], os.O_WRONLY|os.O_CREAT|os.O_EXCL, 0o600); os.write(fd, f"{sys.argv[2]}\n".encode()); os.close(fd)' "$lock_file" "$$" 2>/dev/null; then
      printf 'Another Android release key creation is active or needs recovery: %s\n' "$lock_file" >&2
      exit 1
    fi
    if [[ -e "$signing_dir" ]]; then
      rm "$lock_file"
      printf 'Android signing key already exists; refusing to overwrite it.\n' >&2
      exit 1
    fi
    stage="$(mktemp -d "$signing_parent/.android-release-key.XXXXXX")"
    chmod 700 "$stage"
    printf 'Creating the release key in private staging directory %s\n' "$stage"
    openssl rand -base64 48 > "$stage/password"
    keytool -genkeypair -noprompt -keystore "$stage/release.jks" -storepass:file "$stage/password" -keypass:file "$stage/password" -alias "$alias" -keyalg RSA -keysize 4096 -validity 10000 -dname 'CN=Harness Android Release'
    chmod 600 "$stage/password" "$stage/release.jks"
    python3 -c 'import os,sys; os.rename(sys.argv[1], sys.argv[2])' "$stage" "$signing_dir"
    rm "$lock_file"
    printf 'Created Android release key at %s (alias %s). Keep a separate encrypted backup.\n' "$keystore" "$alias"
    ;;
  sign)
    [[ $# -ge 2 && $# -le 3 ]] || usage
    input="$2"
    output="${3:-${input%.apk}-signed.apk}"
    [[ -f "$input" ]] || { printf 'Unsigned APK not found: %s\n' "$input" >&2; exit 1; }
    [[ -f "$keystore" && -f "$password_file" ]] || { printf 'Android signing key is not prepared; run scripts/android-release.sh create-key first.\n' >&2; exit 1; }
    output_dir="$(dirname "$output")"
    output_name="$(basename "$output")"
    checksum="$output.sha256"
    lock="$output.lock"
    [[ -d "$output_dir" ]] || { printf 'Output directory not found: %s\n' "$output_dir" >&2; exit 1; }
    if ! mkdir "$lock" 2>/dev/null; then
      printf 'Another Android signing operation is active or needs recovery: %s\n' "$lock" >&2
      exit 1
    fi
    scratch=""
    cleanup_sign() {
      if [[ -n "$scratch" && -d "$scratch" ]]; then rm -rf "$scratch"; fi
      if [[ -f "$lock/pid" ]]; then rm "$lock/pid"; fi
      rmdir "$lock"
    }
    trap cleanup_sign EXIT
    printf '%s\n' "$$" > "$lock/pid"
    scratch="$(mktemp -d "$output_dir/.android-sign.XXXXXX")"
    [[ ! -e "$output" && ! -e "$checksum" ]] || { printf 'Refusing to overwrite APK or checksum: %s\n' "$output" >&2; exit 1; }
    if [[ -n "${ANDROID_HOME:-}${ANDROID_SDK_ROOT:-}" ]]; then
      sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT}}"
      apksigner=""
      for build_tools in "$sdk"/build-tools/*; do
        if [[ -x "$build_tools/apksigner" ]]; then
          apksigner="$build_tools/apksigner"
        fi
      done
    else
      if command -v apksigner >/dev/null 2>&1; then
        apksigner="$(command -v apksigner)"
      else
        apksigner=""
      fi
    fi
    [[ -n "$apksigner" && -x "$apksigner" ]] || { printf 'apksigner was not found; install Android SDK build-tools and set ANDROID_HOME.\n' >&2; exit 1; }
    "$apksigner" sign --ks "$keystore" --ks-key-alias "$alias" --ks-pass "file:$password_file" --out "$scratch/$output_name" "$input"
    verification="$("$apksigner" verify --verbose --print-certs "$scratch/$output_name")"
    expected="$(keytool -exportcert -keystore "$keystore" -storepass:file "$password_file" -alias "$alias" | openssl dgst -sha256 -binary | od -An -vtx1 | tr -d ' \n')"
    if ! actual="$(app_signer_sha256 "$verification")" || [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "$actual" != "$expected" ]]; then
      report_certificate_mismatch
      exit 1
    fi
    printf '%s\n' "$verification"
    if command -v shasum >/dev/null; then
      (cd "$scratch" && shasum -a 256 "$output_name" > "$output_name.sha256")
    else
      (cd "$scratch" && sha256sum "$output_name" > "$output_name.sha256")
    fi
    ln "$scratch/$output_name" "$output"
    if ! ln "$scratch/$output_name.sha256" "$checksum"; then
      rm "$output"
      printf 'Could not publish the Android APK checksum without overwriting an existing file.\n' >&2
      exit 1
    fi
    ;;
  recover-checksum)
    [[ $# -eq 2 ]] || usage
    output="$2"
    [[ -f "$output" ]] || { printf 'Signed APK not found: %s\n' "$output" >&2; exit 1; }
    [[ -f "$keystore" && -f "$password_file" ]] || { printf 'Android signing key is not prepared; run scripts/android-release.sh create-key first.\n' >&2; exit 1; }
    output_dir="$(dirname "$output")"
    output_name="$(basename "$output")"
    checksum="$output.sha256"
    lock="$output.lock"
    if ! mkdir "$lock" 2>/dev/null; then
      printf 'Another Android signing operation is active or needs recovery: %s\n' "$lock" >&2
      exit 1
    fi
    scratch=""
    cleanup_recovery() {
      if [[ -n "$scratch" && -d "$scratch" ]]; then rm -rf "$scratch"; fi
      if [[ -f "$lock/pid" ]]; then rm "$lock/pid"; fi
      rmdir "$lock"
    }
    trap cleanup_recovery EXIT
    printf '%s\n' "$$" > "$lock/pid"
    scratch="$(mktemp -d "$output_dir/.android-sign.XXXXXX")"
    [[ ! -e "$checksum" ]] || { printf 'Refusing to overwrite checksum: %s\n' "$checksum" >&2; exit 1; }
    if [[ -n "${ANDROID_HOME:-}${ANDROID_SDK_ROOT:-}" ]]; then
      sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT}}"
      apksigner=""
      for build_tools in "$sdk"/build-tools/*; do
        if [[ -x "$build_tools/apksigner" ]]; then
          apksigner="$build_tools/apksigner"
        fi
      done
    else
      if command -v apksigner >/dev/null 2>&1; then
        apksigner="$(command -v apksigner)"
      else
        apksigner=""
      fi
    fi
    [[ -n "$apksigner" && -x "$apksigner" ]] || { printf 'apksigner was not found; install Android SDK build-tools and set ANDROID_HOME.\n' >&2; exit 1; }
    verification="$("$apksigner" verify --verbose --print-certs "$output")"
    expected="$(keytool -exportcert -keystore "$keystore" -storepass:file "$password_file" -alias "$alias" | openssl dgst -sha256 -binary | od -An -vtx1 | tr -d ' \n')"
    if ! actual="$(app_signer_sha256 "$verification")" || [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "$actual" != "$expected" ]]; then
      report_certificate_mismatch
      exit 1
    fi
    printf '%s\n' "$verification"
    if command -v shasum >/dev/null; then
      digest="$(shasum -a 256 "$output" | awk '{ print $1 }')"
    else
      digest="$(sha256sum "$output" | awk '{ print $1 }')"
    fi
    printf '%s  %s\n' "$digest" "$output_name" > "$scratch/$output_name.sha256"
    ln "$scratch/$output_name.sha256" "$checksum"
    ;;
  *)
    usage
    ;;
esac
