#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Verify android.yml template contains mkdir -p before writing keystore
android_yml="$root_dir/.gitlab/ci/android.yml"
grep -q 'mkdir -p "$(dirname "$keystore_path")"' "$android_yml" || fail "android.yml is missing mkdir -p for keystore_path"

# Verify android-release.yml template contains mkdir -p before writing keystore
android_release_yml="$root_dir/.gitlab/ci/android-release.yml"
mkdir_count=$(grep -c 'mkdir -p "$(dirname "$keystore_path")"' "$android_release_yml" || true)
if [ "$mkdir_count" -lt 2 ]; then
  fail "android-release.yml must have mkdir -p for keystore_path in both apk and aab release jobs (found $mkdir_count)"
fi

# Structural plumbing gate: both release jobs (apk + aab) must refuse a
# declared MAGISK_ANDROID_COMPILE_SDK that no -PcompileSdk carries to gradle
# (the catalog default silently wins; 27.1.0-era platforms;android-DEV hole).
plumb_gate_count=$(grep -c 'is declared but no -PcompileSdk reaches gradle' "$android_release_yml" || true)
if [ "$plumb_gate_count" -lt 2 ]; then
  fail "android-release.yml must gate the compileSdk pairing in both release jobs (found $plumb_gate_count)"
fi

# Simulate keystore creation in a project root (keystore belongs at the root)
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

CI_PROJECT_DIR="$tmp_dir"
RELEASE_KEYSTORE="$(printf 'fake-keystore-content' | base64)"
STORE_PASSWORD="password"
KEY_ALIAS="alias"
KEY_PASSWORD="password"

# Execute logic as written in android.yml
if [ -n "${RELEASE_KEYSTORE:-}" ] && [ -n "${STORE_PASSWORD:-}" ] && [ -n "${KEY_ALIAS:-}" ] && [ -n "${KEY_PASSWORD:-}" ]; then
  keystore_path="${MAGISK_ANDROID_RELEASE_KEYSTORE_PATH:-$CI_PROJECT_DIR/release.jks}"
  mkdir -p "$(dirname "$keystore_path")"
  printf '%s' "$RELEASE_KEYSTORE" | base64 --decode > "$keystore_path"
  chmod 0600 "$keystore_path"
fi

[ -f "$tmp_dir/release.jks" ] || fail "keystore file was not created successfully"
content="$(cat "$tmp_dir/release.jks")"
[ "$content" = "fake-keystore-content" ] || fail "keystore content mismatch: $content"

echo "Keystore path contract tests passed"
