#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# Release Guard — Modular Version
# Source this file and call check_release_guard with appropriate variables set.
# ============================================================================

# Default root depth (2 for scripts/release/, 1 for scripts/)
MAGISK_ROOT_DEPTH="${MAGISK_ROOT_DEPTH:-2}"

# Extract a TOML value from libs.versions.toml
extract_toml_value() {
  local key="$1"
  local file="$2"
  sed -nE "s/^${key}[[:space:]]*=[[:space:]]*\"([^\"]+)\"/\1/p" "$file" | head -n1
}

# Check version extraction from TOML
check_version_extraction() {
  local root_dir="$1"
  local version_file="${root_dir}/${MAGISK_RELEASE_VERSION_FILE:-gradle/libs.versions.toml}"

  if [[ ! -f "$version_file" ]]; then
    echo "ERROR: Missing $version_file" >&2
    return 1
  fi

  VERSION_NAME="$(extract_toml_value "versionName" "$version_file")"
  VERSION_CODE="$(extract_toml_value "versionCode" "$version_file")"
  if [[ -z "$VERSION_NAME" ]]; then
    echo "ERROR: Failed to parse versionName from $version_file" >&2
    return 1
  fi

  echo "- versionName: $VERSION_NAME"
  if [[ -n "$VERSION_CODE" ]]; then
    echo "- versionCode: $VERSION_CODE"
  fi
}

# Check for non-ASCII commit subjects and bodies in the pending release range.
# Subject and body report separately, each with its own policy switch: the 3.6a
# rule keeps commit text ASCII in full, not just the first line. Body bytes are
# checked with PCRE so tab-aligned bodies are not false positives.
check_commit_messages() {
  local root_dir="$1"
  local allow_non_ascii_subject="${2:-false}"
  local allow_non_ascii_body="${3:-false}"
  local commit_range=""
  local range_source=""
  local base_ref=""
  local base_tag=""
  local upstream=""
  local checked=0
  local row=""
  local sha=""
  local message=""
  local subject=""
  local body=""
  local subject_offenders=()
  local body_offenders=()

  if [[ "$allow_non_ascii_subject" == "true" && "$allow_non_ascii_body" == "true" ]]; then
    echo "PASS: commit message ASCII guard disabled by ALLOW_NON_ASCII_COMMIT_SUBJECT/BODY=true"
    return 0
  fi

  if [[ -n "${MAGISK_RELEASE_COMMIT_RANGE:-}" ]]; then
    commit_range="$MAGISK_RELEASE_COMMIT_RANGE"
    range_source="MAGISK_RELEASE_COMMIT_RANGE"
  else
    if [[ -n "${MAGISK_RELEASE_BASE_REF:-}" ]]; then
      base_ref="$MAGISK_RELEASE_BASE_REF"
      range_source="MAGISK_RELEASE_BASE_REF"
    elif [[ -n "${CI_COMMIT_BEFORE_SHA:-}" && ! "$CI_COMMIT_BEFORE_SHA" =~ ^0+$ ]]; then
      base_ref="$CI_COMMIT_BEFORE_SHA"
      range_source="CI_COMMIT_BEFORE_SHA"
    else
      upstream="$(git -C "$root_dir" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
      if [[ -n "$upstream" ]]; then
        base_ref="$upstream"
        range_source="upstream"
      fi
    fi

    if [[ -n "$base_ref" ]]; then
      if ! git -C "$root_dir" rev-parse --verify "${base_ref}^{commit}" >/dev/null 2>&1; then
        echo "FAIL: invalid release commit base ref: $base_ref" >&2
        return 1
      fi
      commit_range="${base_ref}..HEAD"
    else
      base_tag="$(git -C "$root_dir" describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
      if [[ -n "$base_tag" ]]; then
        commit_range="${base_tag}..HEAD"
        range_source="latest release tag"
      else
        echo "FAIL: cannot determine release commit range; set MAGISK_RELEASE_BASE_REF or MAGISK_RELEASE_COMMIT_RANGE." >&2
        return 1
      fi
    fi
  fi

  while IFS= read -r -d '' record; do
    sha="${record%%$'\x02'*}"
    message="${record#*$'\x02'}"
    [[ -z "$sha" || -z "$message" ]] && continue
    checked=$((checked + 1))
    subject="$(printf '%s' "$message" | head -n 1)"
    body="$(printf '%s' "$message" | tail -n +2)"
    if [[ "$allow_non_ascii_subject" != "true" ]] && printf '%s' "$subject" | LC_ALL=C grep -q '[^ -~]'; then
      subject_offenders+=("$sha|$subject")
    fi
    # BusyBox grep in the CI utility image has no -P; the POSIX bracket below keeps
    # the same set (printable ASCII minus tab, negated) as the previous PCRE class.
    if [[ "$allow_non_ascii_body" != "true" ]] && printf '%s' "$body" | LC_ALL=C grep -q "[^ -~$(printf '\t')]"; then
      body_offenders+=("$sha")
    fi
  done < <(git -C "$root_dir" log --no-merges -z --pretty=tformat:'%h%x02%B' "$commit_range")

  if (( checked == 0 )); then
    echo "PASS: commit message check skipped (no commits in range: $commit_range; source: $range_source)"
    return 0
  fi

  local rc=0
  if (( ${#subject_offenders[@]} == 0 )); then
    echo "PASS: commit subjects are ASCII-only ($checked commits, range: $commit_range; source: $range_source)"
  else
    echo "FAIL: non-ASCII commit subject detected (range: $commit_range; source: $range_source)"
    for row in "${subject_offenders[@]}"; do
      sha="${row%%|*}"
      subject="${row#*|}"
      echo " - $sha $subject"
    done
    rc=1
  fi
  if (( ${#body_offenders[@]} == 0 )); then
    echo "PASS: commit bodies are ASCII-only ($checked commits, range: $commit_range; source: $range_source)"
  else
    echo "FAIL: non-ASCII commit body detected (range: $commit_range; source: $range_source)"
    for sha in "${body_offenders[@]}"; do
      echo " - $sha (non-ASCII content in body)"
    done
    rc=1
  fi
  return $rc
}

# Check CHANGELOG section exists
check_changelog_section() {
  local root_dir="$1"
  local version_name="$2"
  local changelog_file="${root_dir}/${MAGISK_RELEASE_CHANGELOG_FILE:-docs/CHANGELOG.md}"

  if [[ ! -f "$changelog_file" ]]; then
    echo "FAIL: missing changelog file ($changelog_file)"
    return 1
  fi

  if grep -Fq "## [v$version_name]" "$changelog_file"; then
    echo "PASS: changelog contains section for v$version_name"
    # CalVer releases decide their date at tag time; the decision must be
    # visible in the section header itself, not only somewhere in the body.
    if [[ "${MAGISK_RELEASE_REQUIRE_CHANGELOG_DATE:-true}" == "true" ]]; then
      local header_line
      header_line="$(grep -F "## [v${version_name}]" "$changelog_file" | head -n 1)"
      if ! printf '%s\n' "$header_line" | grep -Eq -- '- [0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]*$'; then
        echo "FAIL: changelog header for v$version_name must carry the release date ('## [v$version_name] - YYYY-MM-DD')"
        return 1
      fi
      echo "PASS: changelog section for v$version_name is dated"
    fi
    return 0
  else
    echo "FAIL: changelog section not found: ## [v$version_name] in $changelog_file"
    return 1
  fi
}

# versionCode must be exactly last-released + 1 (no jumps, no reuse).
# The CHANGELOG's first version section is the release being prepared; the
# second one is the last released version, whose versionCode is the baseline.
check_versioncode_increment() {
  local root_dir="$1"
  local toml_file="${root_dir}/gradle/libs.versions.toml"
  local changelog_file="${root_dir}/${MAGISK_RELEASE_CHANGELOG_FILE:-docs/CHANGELOG.md}"

  if [[ ! -f "$toml_file" ]]; then
    echo "FAIL: missing version catalog ($toml_file)"
    return 1
  fi
  if [[ ! -f "$changelog_file" ]]; then
    echo "FAIL: missing changelog file ($changelog_file)"
    return 1
  fi

  local current_code prev_code expected
  current_code="$(extract_toml_value versionCode "$toml_file")"
  if [[ ! "$current_code" =~ ^[0-9]+$ ]]; then
    echo "FAIL: versionCode is not numeric: '$current_code' ($toml_file)"
    return 1
  fi

  prev_code="$(awk '
    /^- 版本：`versionCode [0-9]+/ {
      if (++seen == 2) {
        line = $0
        sub(/^- 版本：`versionCode /, "", line)
        sub(/`.*$/, "", line)
        print line
        exit
      }
    }
  ' "$changelog_file")"
  if [[ ! "$prev_code" =~ ^[0-9]+$ ]]; then
    echo "FAIL: cannot read the previous released versionCode from $changelog_file" >&2
    echo "      (expected the second '- versionCode N' line below the in-progress section)" >&2
    return 1
  fi

  expected=$((prev_code + 1))
  if (( current_code != expected )); then
    echo "FAIL: versionCode $current_code is not last-released+1 (last released $prev_code, expected $expected)" >&2
    return 1
  fi
  echo "PASS: versionCode $current_code = last released $prev_code + 1"
}

# Check tag matches version
check_tag_matches_version() {
  local tag_name="$1"
  local version_name="$2"

  if [[ -z "$tag_name" ]]; then
    return 0
  fi

  expected_tag="v$version_name"
  if [[ "$tag_name" != "$expected_tag" ]]; then
    echo "FAIL: tag mismatch. got '$tag_name', expected '$expected_tag' from versionName."
    return 1
  else
    echo "PASS: tag matches versionName ($tag_name)"
    return 0
  fi
}

# Optional: Check whatsnew locales (XposedSmsCode + xinyi-relay)
check_whatsnew_locales() {
  local root_dir="$1"
  local version_name="$2"
  local required_locales=("${@:3}")
  local max_len="${MAGISK_RELEASE_WHATSNEW_MAX_LENGTH:-${MAX_WHATSNEW_LEN:-500}}"
  # Honour the policy-declared directory. The previous hard-coded
  # metadata/android/en-US/changelogs path made this check dead code for every
  # consumer — all of them keep the files under distribution/whatsnew.
  local whatsnew_dir="${root_dir}/${MAGISK_RELEASE_WHATSNEW_DIRECTORY:-distribution/whatsnew}"

  if [[ ! -d "$whatsnew_dir" ]]; then
    echo "FAIL: missing whatsnew directory ($whatsnew_dir)"
    return 1
  fi

  local fail=0
  for locale in "${required_locales[@]}"; do
    file="$whatsnew_dir/whatsnew-$locale"
    if [[ ! -f "$file" ]]; then
      echo "FAIL: required whatsnew locale missing: $locale ($file)"
      fail=1
      continue
    fi

    count="$(wc -m < "$file" | tr -d '[:space:]')"
    if (( count == 0 )); then
      echo "FAIL: $locale is empty ($file)"
      fail=1
    elif (( count > max_len )); then
      echo "FAIL: $locale length=$count exceeds max=$max_len ($file)"
      fail=1
    else
      echo "PASS: $locale length=$count/$max_len"
      # The list shipped to the store must name the version it ships for; a
      # stale whatsnew copied from the last release reads plausible forever.
      if [[ "${MAGISK_RELEASE_REQUIRE_WHATSNEW_VERSION_LINE:-true}" == "true" ]] \
         && ! grep -qF -- "$version_name" "$file"; then
        echo "FAIL: $file never mentions version $version_name"
        fail=1
      fi
    fi
  done

  return $fail
}

# Optional: Check fastlane metadata (xinyi-relay only)
check_fastlane_metadata() {
  local root_dir="$1"
  local required_locales=("${@:2}")
  local min_screenshots="${MAGISK_RELEASE_FASTLANE_MIN_SCREENSHOTS:-${FASTLANE_MIN_SCREENSHOTS:-1}}"
  local fastlane_dir="${root_dir}/fastlane/metadata/android"

  if [[ ! -d "$fastlane_dir" ]]; then
    echo "FAIL: missing fastlane metadata directory ($fastlane_dir)"
    return 1
  fi

  local fail=0
  for locale in "${required_locales[@]}"; do
    local images_dir="$fastlane_dir/$locale/images/phoneScreenshots"
    if [[ ! -d "$images_dir" ]]; then
      if (( min_screenshots > 0 )); then
        echo "FAIL: missing screenshots directory for locale $locale ($images_dir)"
        fail=1
      fi
      continue
    fi

    local count
    count="$(find "$images_dir" -maxdepth 1 -type f | wc -l)"
    if (( count < min_screenshots )); then
      echo "FAIL: locale $locale has $count screenshots, minimum is $min_screenshots"
      fail=1
    else
      echo "PASS: locale $locale has $count screenshots"
    fi
  done

  return $fail
}

# README badge blocks must match gradle/libs.versions.toml +
# gradle-wrapper.properties (tech row) and config/readme-badges.conf
# (platform row). The driver is shared with the GitLab sync job, so the
# release guard and CI can never disagree about what "in sync" means.
check_readme_badges() {
  local root_dir="$1"
  local toolkit_dir script out
  toolkit_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  script="${toolkit_dir}/codegen/sync_readme_badges.sh"
  if [[ ! -f "$script" ]]; then
    echo "FAIL: badge sync driver not found: $script" >&2
    return 1
  fi
  if out="$(bash "$script" --check "$root_dir" 2>&1)"; then
    echo "PASS: README badges in sync with version catalog"
    return 0
  fi
  printf '%s\n' "$out" >&2
  echo "FAIL: README badge blocks are stale (run the sync driver with --write)" >&2
  return 1
}

validate_release_policy() {
  local root_dir="$1"
  local policy_file="${MAGISK_RELEASE_POLICY_FILE:-$root_dir/scripts/config/release-policy.json}"
  [[ -f "$policy_file" ]] || {
    echo "FAIL: release policy missing: $policy_file" >&2
    return 1
  }
  # Capture first, then eval: `eval "$(python3 ...)"` would eval an empty
  # string when the policy is malformed and return 0, silently disabling every
  # policy-driven check.
  local policy_env
  if ! policy_env="$(python3 - "$policy_file" <<'PY'
import json
import re
import shlex
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
required = {
    "version_file", "changelog_file", "require_changelog",
    "require_versioncode_increment", "require_readme_badges", "require_tag_match",
}
missing = sorted(required - data.keys())
if missing:
    raise SystemExit(f"release policy missing keys: {', '.join(missing)}")
for key in ("version_file", "changelog_file"):
    if not isinstance(data[key], str) or not data[key]:
        raise SystemExit(f"release policy {key} must be a non-empty string")
for key in required - {"version_file", "changelog_file"}:
    if not isinstance(data[key], bool):
        raise SystemExit(f"release policy {key} must be boolean")
checks = data.get("project_checks", [])
if not isinstance(checks, list) or any(not isinstance(item, str) or not item.strip() for item in checks):
    raise SystemExit("release policy project_checks must be a list of non-empty strings")
# These names are dispatched as shell function / script names, so refuse
# anything that is not a plain identifier before it reaches the shell.
project_check_names = [item.strip() for item in checks]
for name in project_check_names:
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
        raise SystemExit(f"release policy project_checks entry is not a shell identifier: {name}")
print("MAGISK_RELEASE_PROJECT_CHECKS=" + shlex.quote(" ".join(project_check_names)))
print("MAGISK_RELEASE_VERSION_FILE=" + shlex.quote(data["version_file"]))
print("MAGISK_RELEASE_CHANGELOG_FILE=" + shlex.quote(data["changelog_file"]))
for key in ("require_changelog", "require_versioncode_increment", "require_readme_badges", "require_tag_match"):
    print("MAGISK_RELEASE_" + key.upper() + "=" + shlex.quote(str(data[key]).lower()))
if isinstance(data.get("allow_non_ascii_commit_subject"), bool):
    print("MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_SUBJECT=" + shlex.quote(str(data["allow_non_ascii_commit_subject"]).lower()))
if isinstance(data.get("allow_non_ascii_commit_body"), bool):
    print("MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_BODY=" + shlex.quote(str(data["allow_non_ascii_commit_body"]).lower()))
if isinstance(data.get("whatsnew_locales"), list):
    print("MAGISK_RELEASE_WHATSNEW_LOCALES=" + shlex.quote(" ".join(map(str, data["whatsnew_locales"]))))
if isinstance(data.get("fastlane_locales"), list):
    print("MAGISK_RELEASE_FASTLANE_LOCALES=" + shlex.quote(" ".join(map(str, data["fastlane_locales"]))))
if isinstance(data.get("whatsnew_max_length"), int):
    print("MAGISK_RELEASE_WHATSNEW_MAX_LENGTH=" + str(data["whatsnew_max_length"]))
if isinstance(data.get("fastlane_min_screenshots"), int):
    print("MAGISK_RELEASE_FASTLANE_MIN_SCREENSHOTS=" + str(data["fastlane_min_screenshots"]))
if isinstance(data.get("whatsnew_directory"), str):
    print("MAGISK_RELEASE_WHATSNEW_DIRECTORY=" + shlex.quote(data["whatsnew_directory"]))
PY
)"; then
    return 1
  fi

  # Optional keys are exported, so clear them first: otherwise a value from an
  # earlier policy in the same shell would survive into this one and the
  # policy file would stop being the sole source of truth.
  unset MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_SUBJECT \
    MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_BODY \
    MAGISK_RELEASE_WHATSNEW_LOCALES \
    MAGISK_RELEASE_WHATSNEW_DIRECTORY \
    MAGISK_RELEASE_WHATSNEW_MAX_LENGTH \
    MAGISK_RELEASE_FASTLANE_LOCALES \
    MAGISK_RELEASE_FASTLANE_MIN_SCREENSHOTS \
    MAGISK_RELEASE_PROJECT_CHECKS

  eval "$policy_env"
  export MAGISK_RELEASE_POLICY_FILE="$policy_file"
}

# Dispatch the repo-specific checks declared in release-policy.json.
#
# A check name resolves to, in order:
#   1. a shell function of that name — repo wrappers define their checks as
#      functions so they inherit the toolkit's helpers (extract_toml_value,
#      ROOT_DIR-independent paths, ...);
#   2. a script at <root>/scripts/release/<name>.sh, <root>/scripts/<name>.sh
#      or <root>/scripts/ci/<name>.sh — for projects that already ship the
#      check as a standalone executable.
#
# Every check is invoked as: <check> <root_dir> <version_name> <tag_name>.
# Scripts that ignore trailing arguments are unaffected.
run_project_checks() {
  local root_dir="$1"
  local version_name="$2"
  local tag_name="$3"
  local checks="${MAGISK_RELEASE_PROJECT_CHECKS:-}"

  if [[ -z "${checks// /}" ]]; then
    return 0
  fi

  local fail=0
  local check script candidate
  for check in $checks; do
    if declare -f "$check" >/dev/null 2>&1; then
      echo "Running project check (function): $check"
      "$check" "$root_dir" "$version_name" "$tag_name" || fail=1
      continue
    fi

    script=""
    for candidate in \
      "$root_dir/scripts/release/$check.sh" \
      "$root_dir/scripts/$check.sh" \
      "$root_dir/scripts/ci/$check.sh"; do
      if [[ -f "$candidate" ]]; then
        script="$candidate"
        break
      fi
    done

    if [[ -z "$script" ]]; then
      echo "FAIL: policy requires project check '$check', but it is neither a defined function nor a scripts/**/$check.sh script" >&2
      fail=1
      continue
    fi

    echo "Running project check (script): $check"
    bash "$script" "$root_dir" "$version_name" "$tag_name" || fail=1
  done

  return "$fail"
}

# Main entry point — call this from your repo's wrapper script
check_submodule_pointers() {
  local root_dir="$1"
  local toolkit_dir script out
  toolkit_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  script="${toolkit_dir}/ci/git_hooks/pointer_gate.py"
  if [[ ! -f "$script" ]]; then
    echo "FAIL: pointer gate not found: $script" >&2
    return 1
  fi
  # CI always checks out a detached HEAD (branch or tag pipeline), where the
  # gate cannot map a recorded branch; pointers were already proven by the
  # pre-push gate on the releasing machine, and an unreachable gitlink fails
  # the CI checkout itself. The check therefore guards the local pre-release
  # state only.
  if git -C "$root_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    && ! git -C "$root_dir" symbolic-ref -q HEAD >/dev/null 2>&1; then
    echo "SKIP: detached HEAD (tag or CI checkout); pointers proven at push time"
    return 0
  fi
  if [[ ! -f "${root_dir}/.gitmodules" ]] \
    && [[ -z "$(git -C "$root_dir" ls-tree -r HEAD 2>/dev/null | grep 160000 || true)" ]]; then
    echo "SKIP: no submodules"
    return 0
  fi
  # pre-push semantics without a push: unreachable gitlinks and toolkit include
  # refs fail; a remote branch behind the local chain only prints DRIFT notes,
  # which is the normal state between a retag and its push.
  if out="$(python3 "$script" --mode pre-push --repo "$root_dir" --quiet-clean 2>&1)"; then
    echo "PASS: submodule pointers and toolkit include ref reachable"
    if [[ -n "$out" ]]; then printf '%s\n' "$out" >&2; fi
    return 0
  fi
  printf '%s\n' "$out" >&2
  echo "FAIL: submodule pointer gate refused the current state" >&2
  return 1
}

check_toolkit_pin() {
  local root_dir="$1"
  if ! grep -q "magisk-ci-toolkit" "${root_dir}/.gitlab-ci.yml" 2>/dev/null; then
    echo "SKIP: no toolkit pin surfaces in .gitlab-ci.yml"
    return 0
  fi
  local toolkit_dir script out
  toolkit_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  script="${toolkit_dir}/ci/verify_toolkit_pin.sh"
  if [[ ! -f "$script" ]]; then
    echo "FAIL: toolkit pin verifier not found: $script" >&2
    return 1
  fi
  if out="$(bash "$script" --root "$root_dir" 2>&1)"; then
    echo "PASS: ${out}"
    return 0
  fi
  printf '%s\n' "$out" >&2
  echo "FAIL: toolkit pin surfaces disagree" >&2
  return 1
}

check_gradle_wrapper_sha() {
  local root_dir="$1"
  local props="${root_dir}/gradle/wrapper/gradle-wrapper.properties"
  if [[ ! -f "$props" ]]; then
    echo "SKIP: no gradle wrapper properties"
    return 0
  fi
  local url sha version
  url="$(sed -nE 's/^distributionUrl[=:][[:space:]]*//p' "$props" | head -n1 | tr -d '\r')"
  sha="$(sed -nE 's/^distributionSha256Sum[=:][[:space:]]*//p' "$props" | head -n1 | tr -d '\r')"
  if [[ -z "$url" ]]; then
    echo "FAIL: gradle wrapper has no distributionUrl" >&2
    return 1
  fi
  if [[ "$url" != *.zip ]]; then
    echo "FAIL: gradle wrapper distributionUrl does not end in a zip: $url" >&2
    return 1
  fi
  if [[ -z "$sha" ]]; then
    # The Renovate half-upgrade: the URL moves and the checksum stays behind.
    echo "FAIL: gradle wrapper pins a distribution but no distributionSha256Sum" >&2
    return 1
  fi
  if [[ ! "$sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "FAIL: gradle wrapper distributionSha256Sum is not a sha256: $sha" >&2
    return 1
  fi
  version="$(printf '%s' "$url" | sed -nE 's#.*/gradle-([^-]+)-[^/]*\.zip#\1#p')"
  echo "PASS: gradle wrapper ${version:-distribution} sha256 pinned"
  return 0
}

check_gitlab_ci_lint() {
  local root_dir="$1"
  local yml="${root_dir}/.gitlab-ci.yml"
  if [[ ! -f "$yml" ]]; then
    echo "SKIP: no .gitlab-ci.yml to lint"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "SKIP: curl unavailable for the GitLab CI lint"
    return 0
  fi
  local header
  if [[ -n "${GITLAB_TOKEN:-}" ]]; then
    header="PRIVATE-TOKEN: ${GITLAB_TOKEN}"
  elif [[ -n "${CI_JOB_TOKEN:-}" ]]; then
    header="JOB-TOKEN: ${CI_JOB_TOKEN}"
  else
    echo "SKIP: GitLab CI lint needs GITLAB_TOKEN or CI_JOB_TOKEN"
    return 0
  fi
  local api remote path enc project_id payload resp valid
  api="${CI_API_V4_URL:-https://gitlab.com/api/v4}"
  remote="$(git -C "$root_dir" remote get-url origin 2>/dev/null || true)"
  path="$(printf '%s' "$remote" | sed -nE 's#.*gitlab\.com[:/](.+)\.git$#\1#p')"
  if [[ -z "$path" ]]; then
    echo "SKIP: origin is not a gitlab.com remote (${remote:-none})"
    return 0
  fi
  enc="$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$path")"
  project_id="$(curl -sS --max-time 30 --header "$header" "$api/projects/$enc" 2>/dev/null | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("id", ""))
except Exception: print("")' )" || true
  if [[ -z "$project_id" ]]; then
    echo "SKIP: could not resolve the GitLab project id for $path"
    return 0
  fi
  payload="$(python3 -c 'import json,sys; print(json.dumps({"content": open(sys.argv[1]).read(), "include_jobs": False}))' "$yml")"
  if ! resp="$(curl -sS --max-time 60 -X POST --header "$header" --header "Content-Type: application/json" -d "$payload" "$api/projects/$project_id/ci/lint" 2>&1)"; then
    echo "FAIL: GitLab CI lint request failed" >&2
    return 1
  fi
  valid="$(printf '%s' "$resp" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("valid"))
except Exception: print("parse-error")' )"
  if [[ "$valid" == "True" ]]; then
    echo "PASS: .gitlab-ci.yml passes GitLab lint"
    return 0
  fi
  if [[ "$valid" != "False" ]]; then
    # Auth rejected or a non-JSON body: degrade instead of blocking releases
    # on an environment quirk the other checks cannot see.
    echo "SKIP: GitLab CI lint response unusable with the available token"
    return 0
  fi
  printf '%s' "$resp" | python3 -c 'import json,sys
try:
    for e in (json.load(sys.stdin).get("errors") or []): print("ERROR:", e)
except Exception: pass' >&2
  echo "FAIL: GitLab CI lint rejected .gitlab-ci.yml" >&2
  return 1
}

# Issue-link companion to the Telegram release-notes renderer: every bare #N
# in the tag's changelog section must resolve through the same ladder the
# renderer uses (explicit map > issue base > CI project URL) and must exist on
# its host. Lenient outside CI (WARN only — the local environment cannot see
# the CI-side resolution ladder, so strictness would misfire there); strict
# inside CI, where this guard job turns red early and the telegram release job
# enforces the same verdict before any announcement is sent. Network, token
# and tooling problems stay UNVERIFIED/WARN and never block. Override:
# MAGISK_RELEASE_ISSUE_LINK_STRICT=0 (downgrade) / =1 (force strict).
check_issue_links() {
  local root_dir="$1"
  local tag_name="${2:-}"
  local toolkit_dir script issue_tag
  toolkit_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  script="${toolkit_dir}/ci/telegram_issue_check.py"
  if [[ ! -f "$script" ]]; then
    echo "SKIP: issue-link checker missing from the toolkit snapshot"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: issue-link check needs python3"
    return 0
  fi
  issue_tag="$tag_name"
  if [[ -z "$issue_tag" && -n "${VERSION_NAME:-}" ]]; then
    issue_tag="v${VERSION_NAME}"
  fi
  if [[ -z "$issue_tag" ]]; then
    echo "SKIP: issue-link check has no tag to scan"
    return 0
  fi
  if [[ ! -f "${root_dir}/${MAGISK_RELEASE_CHANGELOG_FILE:-docs/CHANGELOG.md}" ]]; then
    echo "SKIP: issue-link check has no changelog to scan"
    return 0
  fi
  # The declarations feed the resolution ladder (explicit map > base > CI
  # project URL). The GitHub release leg runs this same guard without GitLab's
  # variable injection -- env and CI_PROJECT_URL are both empty there -- so a
  # repo that declared its issue base for the Telegram renderer would still
  # watch every bare #N judged DEAD. When env leaves a key empty, read the
  # declarations out of the checkout's .gitlab-ci.yml top-level variables so
  # one declaration reaches both hosts; the injected env wins per key.
  local issue_base="${MAGISK_TELEGRAM_ISSUE_BASE:-}"
  local issue_links="${MAGISK_TELEGRAM_ISSUE_LINKS:-}"
  if [[ -z "$issue_base" || -z "$issue_links" ]]; then
    local ci_file="$root_dir/.gitlab-ci.yml"
    local vars_script="${toolkit_dir}/ci/gitlab_ci_vars.py"
    if [[ -f "$ci_file" && -f "$vars_script" ]]; then
      local decl_key decl_value
      while IFS='=' read -r decl_key decl_value; do
        if [[ "$decl_key" == "MAGISK_TELEGRAM_ISSUE_BASE" && -z "$issue_base" ]]; then
          issue_base="$decl_value"
        elif [[ "$decl_key" == "MAGISK_TELEGRAM_ISSUE_LINKS" && -z "$issue_links" ]]; then
          issue_links="$decl_value"
        fi
      done < <(python3 "$vars_script" --file "$ci_file" \
        --key MAGISK_TELEGRAM_ISSUE_BASE --key MAGISK_TELEGRAM_ISSUE_LINKS)
      if [[ -n "$issue_base" || -n "$issue_links" ]]; then
        echo "note: issue-link declarations read from $ci_file"
      fi
    fi
  fi
  # The checker decides strictness itself (CLI flag feeds the auto ladder);
  # outside CI it still always exits 0, so the propagation below only bites
  # where the resolution ladder matches the renderer's.
  if ! python3 "$script" \
    --changelog "${root_dir}/${MAGISK_RELEASE_CHANGELOG_FILE:-docs/CHANGELOG.md}" \
    --tag "$issue_tag" \
    --project-url "${CI_PROJECT_URL:-}" \
    --issue-base "$issue_base" \
    --issue-links "$issue_links" \
    --timeout 8 --strict "${MAGISK_RELEASE_ISSUE_LINK_STRICT:-auto}"; then
    echo "FAIL: issue-link strict gate tripped (confirmed-dead, unresolvable, or both-trackers-ambiguous issue reference in the release section). Fix the changelog reference, pin MAGISK_TELEGRAM_ISSUE_LINKS / declare MAGISK_TELEGRAM_ISSUE_BASE, or accept ambiguity with MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS=1." >&2
    return 1
  fi
}


# The commit a release tag points at must be the finalize commit for that
# tag. The 27.1.0 round cut two tags on tips that were not release-notes
# commits (XSC/MiPush), shipping undated sections and whatsnew lists that
# were never pointed at the version; the owner ruled the guard must fail
# such shapes outright. `command git` on purpose: the test suite shadows the
# git function with a stub.
check_finalize_tip() {
  local root_dir="$1"
  local tag_name="$2"
  if ! command git -C "$root_dir" rev-parse --verify HEAD >/dev/null 2>&1; then
    echo "SKIP: finalize-tip check (no git history under $root_dir)"
    return 0
  fi
  local want="$tag_name"
  [[ -z "$want" ]] && want="v${VERSION_NAME:-}"
  if [[ -z "$want" ]]; then
    echo "SKIP: finalize-tip check (neither tag nor version name known)"
    return 0
  fi
  local subject
  subject="$(command git -C "$root_dir" log -1 --format=%s)"
  if [[ "$subject" != "docs(release): finalize $want"* ]]; then
    echo "FAIL: release tip must be 'docs(release): finalize $want ...' - the finalize commit comes last, carrying the dated CHANGELOG section and the whatsnew/fastlane notes"
    return 1
  fi
  echo "PASS: release tip is the finalize commit for $want"
  return 0
}

check_release_guard() {
  local root_dir="${1:-.}"
  local tag_name="${2:-}"

  # Must run before any policy value is read: it is what exports them.
  validate_release_policy "$root_dir" || return 1

  # The policy value wins when present; the env var only supplies the fallback
  # for policies that omit the key.
  local allow_non_ascii="${MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_SUBJECT:-${ALLOW_NON_ASCII_COMMIT_SUBJECT:-false}}"
  local allow_non_ascii_body="${MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_BODY:-${ALLOW_NON_ASCII_COMMIT_BODY:-false}}"

  echo "Release guard"

  local fail=0
  export VERSION_NAME=""

  check_version_extraction "$root_dir" || fail=1
  check_commit_messages "$root_dir" "$allow_non_ascii" "$allow_non_ascii_body" || fail=1
  if [[ "${MAGISK_RELEASE_REQUIRE_CHANGELOG:-true}" == true ]]; then check_changelog_section "$root_dir" "$VERSION_NAME" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_VERSIONCODE_INCREMENT:-true}" == true ]]; then check_versioncode_increment "$root_dir" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_README_BADGES:-true}" == true ]]; then check_readme_badges "$root_dir" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_TAG_MATCH:-true}" == true ]]; then check_tag_matches_version "$tag_name" "$VERSION_NAME" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_SUBMODULE_POINTERS:-true}" == true ]]; then check_submodule_pointers "$root_dir" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_TOOLKIT_PIN:-true}" == true ]]; then check_toolkit_pin "$root_dir" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_WRAPPER_SHA:-true}" == true ]]; then check_gradle_wrapper_sha "$root_dir" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_CI_LINT:-true}" == true ]]; then check_gitlab_ci_lint "$root_dir" || fail=1; fi
  # Lenient outside CI, strict inside CI: see check_issue_links above.
  if [[ "${MAGISK_RELEASE_REQUIRE_ISSUE_LINKS:-true}" == true ]]; then check_issue_links "$root_dir" "$tag_name" || fail=1; fi
  if [[ "${MAGISK_RELEASE_REQUIRE_FINALIZE_TIP:-true}" == true ]]; then check_finalize_tip "$root_dir" "$tag_name" || fail=1; fi

  # Play listing metadata is optional and declared per project in the policy.
  if [[ -n "${MAGISK_RELEASE_WHATSNEW_LOCALES:-}" ]]; then
    # shellcheck disable=SC2086
    check_whatsnew_locales "$root_dir" "$VERSION_NAME" ${MAGISK_RELEASE_WHATSNEW_LOCALES} || fail=1
  fi
  if [[ -n "${MAGISK_RELEASE_FASTLANE_LOCALES:-}" ]]; then
    # shellcheck disable=SC2086
    FASTLANE_MIN_SCREENSHOTS="${MAGISK_RELEASE_FASTLANE_MIN_SCREENSHOTS:-${FASTLANE_MIN_SCREENSHOTS:-1}}" \
      check_fastlane_metadata "$root_dir" ${MAGISK_RELEASE_FASTLANE_LOCALES} || fail=1
  fi

  # Project-specific checks, dispatched from the same policy file.
  run_project_checks "$root_dir" "$VERSION_NAME" "$tag_name" || fail=1

  if (( fail != 0 )); then
    echo "Release guard failed." >&2
    return 1
  fi

  echo "Release guard passed."
  return 0
}

# If sourced directly (not from a wrapper), run with defaults
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  if [[ -n "${1:-}" ]] && [[ -d "$1" ]]; then
    ROOT_DIR="$1"
    TAG_NAME="${2:-}"
  else
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    ROOT_DIR="$(cd "${SCRIPT_DIR}$(printf '/..%.s' $(seq 1 "${MAGISK_ROOT_DEPTH}"))" && pwd)"
    TAG_NAME="${1:-}"
  fi

  check_release_guard "$ROOT_DIR" "$TAG_NAME"
fi
