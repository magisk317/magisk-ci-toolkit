#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
template="$root_dir/.gitlab/ci/telegram.yml"

auto_fail() {
  echo "FAIL: $*" >&2
  exit 1
}
assert_contains() {
  local value=$1 expected=$2 message=$3
  [[ "$value" == *"$expected"* ]] || auto_fail "$message"
}
assert_not_contains() {
  local value=$1 unexpected=$2 message=$3
  [[ "$value" != *"$unexpected"* ]] || auto_fail "$message"
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
script="$tmp_dir/gitlab-telegram-ci.sh"
capture="$tmp_dir/curl-args.txt"

# Same extraction contract as test_gitlab_telegram_ci.sh: pull the CI heredoc
# out of the template and keep it valid bash.
awk '
  /cat > \/tmp\/magisk_telegram_ci[.]sh <<.MAGISK_TELEGRAM_CI_EOF./ {
    capture = 1
    next
  }
  capture && /MAGISK_TELEGRAM_CI_EOF/ { exit }
  capture {
    sub(/^      /, "")
    print
  }
' "$template" > "$script"
bash -n "$script"

work="$tmp_dir/work"
mkdir -p "$work/gradle" "$work/ci-dist/demo" "$work/artifacts"
touch "$work/artifacts/Demo-ci_arm64-v8a.apk"
printf '[versions]\nversionName = "27.1.0"\n' > "$work/gradle/libs.versions.toml"

curl() {
  printf '%s\n' "$@" > "$CAPTURE_FILE"
  printf '%s\n' '{"ok":true,"result":[{"message_id":123}]}'
}
export -f curl

# Runs the extracted CI card script with one OTA version-path value and
# echoes the captured sendMediaGroup request. CI_PROJECT_DIR is pinned to the
# fixture because GitLab jobs define it as a predefined variable; without the
# pin, the card script's ${CI_PROJECT_DIR:-.} base would resolve the OTA
# version path against the runner's build directory instead of the fixture.
run_card() {
  local ota_path=$1
  rm -f "$capture"
  CAPTURE_FILE="$capture" \
  MAGISK_CI_TOOLKIT_DIR="$root_dir" \
  CI_PROJECT_DIR="$work" \
  TG_BOT_TOKEN=test \
  TG_CHAT_ID=test \
  MAGISK_TELEGRAM_PROJECT_NAME=DemoApp \
  MAGISK_TELEGRAM_PROJECT_TAG='#DemoApp' \
  MAGISK_TELEGRAM_PIN=false \
  CI_PROJECT_NAME=DemoApp \
  CI_COMMIT_BRANCH=beta \
  CI_COMMIT_SHA=0000000000000000000000000000000000000000 \
  CI_COMMIT_TITLE='chore(ci): exercise the version resolver' \
  CI_PIPELINE_ID=2790756571 \
  CI_PIPELINE_URL=https://gitlab.com/example/demo/-/pipelines/2790756571 \
  MAGISK_TELEGRAM_OTA_VERSION_PATH="$ota_path" \
    bash -c "cd '$work' && bash '$script'" >/dev/null
  cat "$capture"
}

ota_version='27.1.2-20270102_081414'

# 1. OTA version file present: card title and hashtag follow the delivered
#    version, not the CalVer placeholder kept in the toml.
printf '%s\n' "$ota_version" > "$work/ci-dist/demo/version.txt"
captured="$(run_card 'ci-dist/demo/version.txt')"
assert_contains "$captured" 'v27.1.2-20270102_081414' \
  'CI card title should use the OTA version file'
assert_contains "$captured" '#v27_1_2_20270102_081414' \
  'CI card hashtag should sanitize the OTA version file'
assert_not_contains "$captured" '#v27_1_0' \
  'placeholder toml version must not win over the OTA version file'

# 2. Path configured but the file is missing: fall back to the toml baseline.
rm -f "$work/ci-dist/demo/version.txt"
captured="$(run_card 'ci-dist/demo/version.txt')"
assert_contains "$captured" '#v27_1_0' \
  'missing OTA version file should fall back to the toml versionName'
assert_not_contains "$captured" '20270102_081414' \
  'absent OTA version file must not leak into the card'

# 3. Path configured, file present but empty: content must be non-empty.
: > "$work/ci-dist/demo/version.txt"
captured="$(run_card 'ci-dist/demo/version.txt')"
assert_contains "$captured" '#v27_1_0' \
  'empty OTA version file should fall back to the toml versionName'

# 4. Consumers that never opted in (empty env): the file must be ignored.
printf '%s\n' "$ota_version" > "$work/ci-dist/demo/version.txt"
captured="$(run_card '')"
assert_contains "$captured" '#v27_1_0' \
  'without MAGISK_TELEGRAM_OTA_VERSION_PATH the toml baseline must win'

echo 'Telegram CI OTA version source test passed'
