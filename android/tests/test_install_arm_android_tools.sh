#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
installer="$root_dir/android/install_arm_android_tools.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

sdk_root="$tmp/android-sdk"
mkdir -p "$sdk_root/build-tools/38.0.0-rc1" "$sdk_root/build-tools/37.0.0"
tool_prefix="$tmp/bin"
mkdir -p "$tool_prefix"

for tool in aidl aapt2; do
  printf "#!/bin/sh\necho \"%s\"\n" "$tool" > "$tool_prefix/$tool"
  chmod +x "$tool_prefix/$tool"
done

export ANDROID_HOME="$sdk_root"
export MAGISK_ARM_TOOL_PREFIX="$tool_prefix"
export MAGISK_ANDROID_BUILD_TOOLS_VERSION="38.0.0-rc1"
# Keep the fixture independent from the host's shell startup environment.
export BASH_ENV=

# First install: copy only to the selected build-tools directory.
bash "$installer" >/dev/null
[[ -x "$sdk_root/build-tools/38.0.0-rc1/aidl" ]] || { echo "aidl missing in 38.0.0-rc1" >&2; exit 1; }
[[ -x "$sdk_root/build-tools/38.0.0-rc1/aapt2" ]] || { echo "aapt2 missing in 38.0.0-rc1" >&2; exit 1; }
[[ ! -e "$sdk_root/build-tools/37.0.0/aidl" ]] || { echo "legacy build-tools unexpectedly modified" >&2; exit 1; }

# Second install: detect existing copies via cmp and remain idempotent.
second_output="$(bash "$installer")"
if ! grep -q "(already installed)" <<<"$second_output"; then
  echo "Expected idempotence logging not found: $second_output" >&2
  exit 1
fi

echo "install_arm_android_tools tests passed"
