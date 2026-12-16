#!/usr/bin/env bash
set -euo pipefail

# The Telegram CI template creates this state only after the media upload succeeds.
# A marker is therefore an announcement receipt, not merely a successful build.
project_dir="${CI_PROJECT_DIR:-.}"
state="$project_dir/.telegram_ci_state"
[ -f "$state" ] || exit 0

read_version() {
  local relative_path="${1:-}"
  case "$relative_path" in
    ""|/*|*..*) return 1 ;;
  esac
  local file="$project_dir/$relative_path"
  [ -f "$file" ] || return 1
  tr -d '\r\n' < "$file"
}

version_path="${MAGISK_TELEGRAM_OTA_VERSION_PATH:-}"
runtime_version_path="${MAGISK_TELEGRAM_OTA_RUNTIME_VERSION_PATH:-$version_path}"
marker_relative_path="${MAGISK_TELEGRAM_OTA_MARKER_PATH:-ci-dist/telegram-announcement.txt}"

manager_version="$(read_version "$version_path" || true)"
runtime_version="$(read_version "$runtime_version_path" || true)"
if [ -z "$manager_version" ] || [ -z "$runtime_version" ] || [ "$manager_version" != "$runtime_version" ]; then
  echo "Telegram delivery has no matching OTA versions; marker skipped."
  exit 0
fi

case "$marker_relative_path" in
  ""|/*|*..*)
    echo "Invalid MAGISK_TELEGRAM_OTA_MARKER_PATH; marker skipped." >&2
    exit 0
    ;;
esac
marker="$project_dir/$marker_relative_path"
mkdir -p "$(dirname "$marker")"
tmp="${marker}.tmp.$$"
trap 'rm -f "$tmp"' EXIT
printf 'pipeline_id=%s\ncommit=%s\nmanager_version=%s\nruntime_version=%s\n' \
  "${CI_PIPELINE_ID:-}" "${CI_COMMIT_SHA:-}" "$manager_version" "$runtime_version" > "$tmp"
mv "$tmp" "$marker"
trap - EXIT
printf 'Telegram OTA marker written: %s\n' "$marker_relative_path"
