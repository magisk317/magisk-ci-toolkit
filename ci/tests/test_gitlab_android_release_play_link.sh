#!/usr/bin/env bash
# The patterns below are fixed strings consumed by grep -F; the $ expansions
# and trailing backslashes they contain are the point, not quoting mistakes.
# shellcheck disable=SC2016,SC1003
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
template="$root_dir/.gitlab/ci/android-release.yml"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

count_matches() {
  local pattern=$1 file=$2 count
  count="$(grep -cF -- "$pattern" "$file" || true)"
  printf '%s' "${count:-0}"
}

calls="$(count_matches 'release_notes.sh" "${release_notes_args[@]}"' "$template")"
arrays="$(count_matches 'release_notes_args=(' "$template")"
gates="$(count_matches 'if [[ "${MAGISK_ANDROID_RELEASE_SHOW_PLAY_LINK:-true}" != "true" ]]; then' "$template")"
opt_outs="$(count_matches 'release_notes_args+=(--no-play-link)' "$template")"
play_urls="$(count_matches '--play-url "${MAGISK_ANDROID_RELEASE_PLAY_URL:-}"' "$template")"

# The template drives three release surfaces (GitLab release, Xposed-Modules-Repo,
# GitHub release). Every release_notes.sh call must route through one gated
# array; a leg missing the gate resurrects the Play badge for projects that
# retired Play, because release_notes.sh defaults the Play URL to
# play.google.com from the package name when --play-url is empty.
for pair in "calls:$calls" "arrays:$arrays" "gates:$gates" "opt_outs:$opt_outs" "play_urls:$play_urls"; do
  [[ "${pair#*:}" == "3" ]] || fail "expected 3 ${pair%%:*} in android-release.yml, found ${pair#*:}"
done

# The pre-gate shape was a backslash-continuation call right after the env
# prefix; its return means a leg bypassed the gated array form again.
if grep -qF -- 'release_notes.sh" \' "$template"; then
  fail "a continuation-style release_notes.sh call bypasses the SHOW_PLAY_LINK gate"
fi

# Prefix-assignment call sites must keep their per-leg environment.
grep -qF -- 'MAGISK_RELEASE_PLATFORM=github \' "$template" \
  || fail "release:github lost its MAGISK_RELEASE_PLATFORM prefix"
grep -qF -- 'GH_TOKEN="$XPOSED_MODULES_REPO_TOKEN" \' "$template" \
  || fail "modules-repo lost its GH_TOKEN prefix"

echo 'android-release Play badge gate contract test passed'
