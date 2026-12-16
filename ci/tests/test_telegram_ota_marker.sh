#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hook="$script_dir/../telegram_ota_marker.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

mkdir -p "$tmp_dir/ci-dist/com.example.app" "$tmp_dir/ci-dist/runtime"
printf '%s' '1.2.3-20261128_120000' > "$tmp_dir/ci-dist/com.example.app/version.txt"
printf '%s' '1.2.3-20261128_120000' > "$tmp_dir/ci-dist/runtime/version.txt"

CI_PROJECT_DIR="$tmp_dir" \
  MAGISK_TELEGRAM_OTA_VERSION_PATH='ci-dist/com.example.app/version.txt' \
  bash "$hook"
[ ! -e "$tmp_dir/ci-dist/telegram-announcement.txt" ] || {
  echo 'OTA marker was created without a successful Telegram state' >&2
  exit 1
}

printf 'ids=123\nchat=private-chat\n' > "$tmp_dir/.telegram_ci_state"
(
  CI_PROJECT_DIR="$tmp_dir" \
  CI_PIPELINE_ID=456 \
  CI_COMMIT_SHA=abcdef123456 \
  MAGISK_TELEGRAM_OTA_VERSION_PATH='ci-dist/com.example.app/version.txt' \
  MAGISK_TELEGRAM_OTA_RUNTIME_VERSION_PATH='ci-dist/runtime/version.txt' \
  bash "$hook"
)
marker="$tmp_dir/ci-dist/telegram-announcement.txt"
grep -Fxq 'pipeline_id=456' "$marker"
grep -Fxq 'commit=abcdef123456' "$marker"
grep -Fxq 'manager_version=1.2.3-20261128_120000' "$marker"
grep -Fxq 'runtime_version=1.2.3-20261128_120000' "$marker"
if grep -Eq 'ids=|chat=' "$marker"; then
  echo 'OTA marker leaked Telegram delivery coordinates' >&2
  exit 1
fi

printf '%s' '1.2.3-20261128_120001' > "$tmp_dir/ci-dist/runtime/version.txt"
rm -f "$marker"
CI_PROJECT_DIR="$tmp_dir" \
  MAGISK_TELEGRAM_OTA_VERSION_PATH='ci-dist/com.example.app/version.txt' \
  MAGISK_TELEGRAM_OTA_RUNTIME_VERSION_PATH='ci-dist/runtime/version.txt' \
  bash "$hook"
[ ! -e "$marker" ] || {
  echo 'OTA marker survived a version mismatch' >&2
  exit 1
}

echo 'telegram OTA marker tests passed'
