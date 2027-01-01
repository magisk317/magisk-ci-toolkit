#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"

source "$root_dir/release/check_release_guard.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
state_dir="$tmp_dir/state"
mkdir -p "$state_dir"
badge_calls_file="$state_dir/badge-calls"
allow_non_ascii_file="$state_dir/allow-non-ascii"
allow_non_ascii_body_file="$state_dir/allow-non-ascii-body"
printf '0\n' > "$badge_calls_file"

# The guard is driven through $(...) in the tests, so every observation a stub
# makes has to go to a file — a shell variable would be lost in the subshell.
check_readme_badges() {
  printf '%s\n' "$(( $(cat "$badge_calls_file") + 1 ))" > "$badge_calls_file"
  return 0
}

# Back up the real implementation BEFORE the stub below shadows it: case 7b
# restores it with `source` to exercise the actual subject/body semantics.
declare -f check_commit_messages > "$state_dir/real-commit-messages.sh"

check_commit_messages() {
  printf '%s\n' "$2" > "$allow_non_ascii_file"
  printf '%s\n' "${3:-}" > "$allow_non_ascii_body_file"
  return 0
}

make_repo() {
  local dir="$1"
  local policy_json="$2"
  mkdir -p "$dir/gradle" "$dir/docs" "$dir/distribution/whatsnew" \
    "$dir/scripts/config" "$dir/scripts/release" "$dir/scripts/ci"
  # Mirrors the real catalogs, which quote both values.
  printf 'versionName = "3.3.1"\nversionCode = "331"\n' > "$dir/gradle/libs.versions.toml"
  cat > "$dir/docs/CHANGELOG.md" <<'MD'
## [v3.3.1] - 2027-01-01

- 版本：`versionCode 331` · `versionName 3.3.1`

---

## [v3.3.0] - 2026-12-01

- 版本：`versionCode 330` · `versionName 3.3.0`

---
MD
  printf 'bug fixes for 3.3.1\n' > "$dir/distribution/whatsnew/whatsnew-en-US"
  printf '3.3.1 修复若干问题\n' > "$dir/distribution/whatsnew/whatsnew-zh-CN"
  printf '%s\n' "$policy_json" > "$dir/scripts/config/release-policy.json"
}

base_policy() {
  cat <<'JSON'
{
  "version_file": "gradle/libs.versions.toml",
  "changelog_file": "docs/CHANGELOG.md",
  "require_changelog": true,
  "require_versioncode_increment": true,
  "require_readme_badges": true,
  "require_tag_match": true,
  "allow_non_ascii_commit_subject": false,
  "whatsnew_locales": ["en-US", "zh-CN"],
  "project_checks": []
}
JSON
}

policy_with() {
  printf '%s' "$(base_policy)" | python3 -c "$1"
}

# ---------------------------------------------------------------------------
# 1. The guard runs the policy-declared whatsnew locales against the
#    policy-declared directory, not the old hard-coded metadata path.
# ---------------------------------------------------------------------------
repo="$tmp_dir/repo-ok"
make_repo "$repo" "$(base_policy)"
export MAGISK_RELEASE_POLICY_FILE="$repo/scripts/config/release-policy.json"

out="$(check_release_guard "$repo" v3.3.1)"
[[ "$out" == *"PASS: en-US length="* ]] || { echo "FAIL: en-US whatsnew not checked: $out" >&2; exit 1; }
[[ "$out" == *"PASS: zh-CN length="* ]] || { echo "FAIL: zh-CN whatsnew not checked: $out" >&2; exit 1; }
[[ "$out" == *"Release guard passed"* ]] || { echo "FAIL: guard should pass: $out" >&2; exit 1; }
[[ "$(cat "$badge_calls_file")" == "1" ]] || {
  echo "FAIL: README badge check must run once, ran $(cat "$badge_calls_file")" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 2. A missing whatsnew file must fail the guard.
# ---------------------------------------------------------------------------
repo_missing="$tmp_dir/repo-missing"
make_repo "$repo_missing" "$(base_policy)"
rm -f "$repo_missing/distribution/whatsnew/whatsnew-zh-CN"
export MAGISK_RELEASE_POLICY_FILE="$repo_missing/scripts/config/release-policy.json"

set +e
out_missing="$(check_release_guard "$repo_missing" v3.3.1 2>&1)"
rc_missing=$?
set -e
(( rc_missing != 0 )) || { echo "FAIL: missing whatsnew must fail the guard" >&2; exit 1; }
[[ "$out_missing" == *"required whatsnew locale missing: zh-CN"* ]] || {
  echo "FAIL: unexpected output: $out_missing" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 3. project_checks declared in the policy are dispatched: a function first...
# ---------------------------------------------------------------------------
repo_fn="$tmp_dir/repo-fn"
make_repo "$repo_fn" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d["project_checks"]=["my_function_check"]; print(json.dumps(d))')"
export MAGISK_RELEASE_POLICY_FILE="$repo_fn/scripts/config/release-policy.json"

project_check_log="$state_dir/function-check.log"
: > "$project_check_log"
# Invoked indirectly by run_project_checks().
# shellcheck disable=SC2329
my_function_check() {
  printf 'function %s %s %s\n' "$1" "$2" "$3" >> "$project_check_log"
  return 0
}

out_fn="$(check_release_guard "$repo_fn" v3.3.1)"
[[ "$out_fn" == *"Running project check (function): my_function_check"* ]] || {
  echo "FAIL: function project check was not dispatched: $out_fn" >&2; exit 1
}
[[ "$(cat "$project_check_log")" == "function $repo_fn 3.3.1 v3.3.1" ]] || {
  echo "FAIL: project check arguments are wrong: $(cat "$project_check_log")" >&2; exit 1
}
unset -f my_function_check

# ---------------------------------------------------------------------------
# 4. ...then a script under scripts/ when no function is defined.
# ---------------------------------------------------------------------------
repo_sh="$tmp_dir/repo-sh"
make_repo "$repo_sh" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d["project_checks"]=["my_script_check"]; print(json.dumps(d))')"
script_log="$state_dir/script-check.log"
: > "$script_log"
# The %%s escapes and single-quoted body are deliberate: they are the text of
# the generated script, not format expressions for this printf.
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nprintf "script %%s %%s %%s\\n" "$1" "$2" "$3" >> "%s"\nexit 0\n' "$script_log" \
  > "$repo_sh/scripts/release/my_script_check.sh"
export MAGISK_RELEASE_POLICY_FILE="$repo_sh/scripts/config/release-policy.json"

out_sh="$(check_release_guard "$repo_sh" v3.3.1)"
[[ "$out_sh" == *"Running project check (script): my_script_check"* ]] || {
  echo "FAIL: script project check was not dispatched: $out_sh" >&2; exit 1
}
[[ "$(cat "$script_log")" == "script $repo_sh 3.3.1 v3.3.1" ]] || {
  echo "FAIL: script project check arguments are wrong: $(cat "$script_log")" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 5. A policy check with no implementation fails closed instead of silently
#    passing.
# ---------------------------------------------------------------------------
repo_gone="$tmp_dir/repo-gone"
make_repo "$repo_gone" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d["project_checks"]=["does_not_exist_check"]; print(json.dumps(d))')"
export MAGISK_RELEASE_POLICY_FILE="$repo_gone/scripts/config/release-policy.json"

set +e
out_gone="$(check_release_guard "$repo_gone" v3.3.1 2>&1)"
rc_gone=$?
set -e
(( rc_gone != 0 )) || { echo "FAIL: unimplemented project check must fail the guard" >&2; exit 1; }
[[ "$out_gone" == *"policy requires project check 'does_not_exist_check'"* ]] || {
  echo "FAIL: unexpected output: $out_gone" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 6. A check name that is not a plain shell identifier is rejected while the
#    policy is parsed, before it can reach the shell.
# ---------------------------------------------------------------------------
repo_bad="$tmp_dir/repo-bad"
make_repo "$repo_bad" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d["project_checks"]=["ok_check; rm -rf /"]; print(json.dumps(d))')"
export MAGISK_RELEASE_POLICY_FILE="$repo_bad/scripts/config/release-policy.json"

set +e
out_bad="$(validate_release_policy "$repo_bad" 2>&1)"
rc_bad=$?
set -e
(( rc_bad != 0 )) || { echo "FAIL: non-identifier check name must be rejected" >&2; exit 1; }
[[ "$out_bad" == *"not a shell identifier"* ]] || { echo "FAIL: unexpected output: $out_bad" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 7. allow_non_ascii_commit_subject from the policy reaches the commit-subject
#    check.
# ---------------------------------------------------------------------------
repo_ascii="$tmp_dir/repo-ascii"
make_repo "$repo_ascii" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d["allow_non_ascii_commit_subject"]=True; print(json.dumps(d))')"
export MAGISK_RELEASE_POLICY_FILE="$repo_ascii/scripts/config/release-policy.json"

check_release_guard "$repo_ascii" v3.3.1 >/dev/null
[[ "$(cat "$allow_non_ascii_file")" == "true" ]] || {
  echo "FAIL: policy allow_non_ascii_commit_subject was not honoured (got '$(cat "$allow_non_ascii_file")')" >&2; exit 1
}
[[ "$(cat "$allow_non_ascii_body_file")" == "false" ]] || {
  echo "FAIL: subject-only policy must pass the independent body default (got '$(cat "$allow_non_ascii_body_file")')" >&2; exit 1
}

# An env var still decides the fallback for policies that omit the key.
repo_fallback="$tmp_dir/repo-fallback"
make_repo "$repo_fallback" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d.pop("allow_non_ascii_commit_subject", None); print(json.dumps(d))')"
export MAGISK_RELEASE_POLICY_FILE="$repo_fallback/scripts/config/release-policy.json"

ALLOW_NON_ASCII_COMMIT_SUBJECT=true check_release_guard "$repo_fallback" v3.3.1 >/dev/null
[[ "$(cat "$allow_non_ascii_file")" == "true" ]] || {
  echo "FAIL: env fallback not honoured (got '$(cat "$allow_non_ascii_file")')" >&2; exit 1
}
check_release_guard "$repo_fallback" v3.3.1 >/dev/null
[[ "$(cat "$allow_non_ascii_file")" == "false" ]] || {
  echo "FAIL: default should be false (got '$(cat "$allow_non_ascii_file")')" >&2; exit 1
}

# The body switch dispatches the same way.
repo_body_policy="$tmp_dir/repo-body-policy"
make_repo "$repo_body_policy" "$(policy_with '
import json,sys
d=json.load(sys.stdin); d["allow_non_ascii_commit_body"]=True; print(json.dumps(d))')"
export MAGISK_RELEASE_POLICY_FILE="$repo_body_policy/scripts/config/release-policy.json"

check_release_guard "$repo_body_policy" v3.3.1 >/dev/null
[[ "$(cat "$allow_non_ascii_body_file")" == "true" ]] || {
  echo "FAIL: policy allow_non_ascii_commit_body was not honoured (got '$(cat "$allow_non_ascii_body_file")')" >&2; exit 1
}
unset MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_SUBJECT MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_BODY

echo "Release guard policy dispatch tests passed"

# ---------------------------------------------------------------------------
# 7b. check_commit_messages semantics on real repos (real implementation
#     restored from backup): subject and body report separately, each switch
#     silences only its own check, and tab-aligned ASCII bodies are not false
#     positives.
# ---------------------------------------------------------------------------
# real-commit-messages.sh is generated into the mktemp state dir at runtime, so
# static analysis cannot follow it.
# shellcheck disable=SC1091
source "$state_dir/real-commit-messages.sh"

repo_subj="$tmp_dir/repo-subj"
git init -q "$repo_subj"
git -C "$repo_subj" -c user.name=t -c user.email=t@example.com commit --allow-empty -q -m "中文 subject"
set +e
out_subj="$(MAGISK_RELEASE_COMMIT_RANGE=HEAD check_commit_messages "$repo_subj" false false 2>&1)"
rc_subj=$?
set -e
(( rc_subj != 0 )) || { echo "FAIL: non-ASCII subject must fail: $out_subj" >&2; exit 1; }
[[ "$out_subj" == *"non-ASCII commit subject"* ]] || { echo "FAIL: subject offender not reported: $out_subj" >&2; exit 1; }
[[ "$out_subj" != *"non-ASCII commit body"* ]] || { echo "FAIL: ascii body must not be flagged: $out_subj" >&2; exit 1; }

repo_body="$tmp_dir/repo-body"
git init -q "$repo_body"
git -C "$repo_body" -c user.name=t -c user.email=t@example.com commit --allow-empty -q -m "ascii subject" -m "中文 body"
set +e
out_body="$(MAGISK_RELEASE_COMMIT_RANGE=HEAD check_commit_messages "$repo_body" false false 2>&1)"
rc_body=$?
set -e
(( rc_body != 0 )) || { echo "FAIL: non-ASCII body must fail: $out_body" >&2; exit 1; }
[[ "$out_body" == *"non-ASCII commit body"* ]] || { echo "FAIL: body offender not reported: $out_body" >&2; exit 1; }
[[ "$out_body" != *"non-ASCII commit subject"* ]] || { echo "FAIL: ascii subject must not be flagged: $out_body" >&2; exit 1; }
out_body_ok="$(MAGISK_RELEASE_COMMIT_RANGE=HEAD MAGISK_RELEASE_ALLOW_NON_ASCII_COMMIT_BODY=true check_commit_messages "$repo_body" false true 2>&1)"
rc_body_ok=$?
(( rc_body_ok == 0 )) || { echo "FAIL: body switch must silence the body check: $out_body_ok" >&2; exit 1; }

repo_tab="$tmp_dir/repo-tab"
git init -q "$repo_tab"
printf 'ascii subject\n\nbody col1\tcol2\n' > "$repo_tab/msg"
git -C "$repo_tab" -c user.name=t -c user.email=t@example.com commit --allow-empty -q -F "$repo_tab/msg"
out_tab="$(MAGISK_RELEASE_COMMIT_RANGE=HEAD check_commit_messages "$repo_tab" false false 2>&1)"
rc_tab=$?
(( rc_tab == 0 )) || { echo "FAIL: tab-aligned ascii body must pass: $out_tab" >&2; exit 1; }
[[ "$out_tab" == *"PASS: commit bodies are ASCII-only"* ]] || { echo "FAIL: tab body pass output: $out_tab" >&2; exit 1; }
unset MAGISK_RELEASE_COMMIT_RANGE

# Restore the stub for any later case that relies on it.
check_commit_messages() {
  printf '%s\n' "$2" > "$allow_non_ascii_file"
  printf '%s\n' "${3:-}" > "$allow_non_ascii_body_file"
  return 0
}
# ---------------------------------------------------------------------------
# 8. The gradle wrapper sha check: a pinned distribution with a checksum
#    passes; the Renovate half-upgrade (URL moved, checksum behind) fails.
# ---------------------------------------------------------------------------
repo_wrap="$tmp_dir/repo-wrap"
make_repo "$repo_wrap" "$(base_policy)"
export MAGISK_RELEASE_POLICY_FILE="$repo_wrap/scripts/config/release-policy.json"
mkdir -p "$repo_wrap/gradle/wrapper"
printf "distributionUrl=https\\://services.gradle.org/distributions/gradle-9.9.0-bin.zip\ndistributionSha256Sum=0b00b0ffe07c4d4789c12d4935a44a7057d55774b7540bd4a3f76f336deb177a\n" \
  > "$repo_wrap/gradle/wrapper/gradle-wrapper.properties"
out_wrap="$(check_gradle_wrapper_sha "$repo_wrap" 2>&1)"
[[ "$out_wrap" == *"PASS: gradle wrapper 9.9.0 sha256 pinned"* ]] || {
  echo "FAIL: wrapper sha pass expected: $out_wrap" >&2; exit 1
}
printf "distributionUrl=https\\://services.gradle.org/distributions/gradle-9.9.0-bin.zip\n" \
  > "$repo_wrap/gradle/wrapper/gradle-wrapper.properties"
set +e
out_wrap="$(check_gradle_wrapper_sha "$repo_wrap" 2>&1)"
rc_wrap=$?
set -e
(( rc_wrap != 0 )) || { echo "FAIL: missing wrapper sha must fail" >&2; exit 1; }
[[ "$out_wrap" == *"no distributionSha256Sum"* ]] || {
  echo "FAIL: unexpected missing-sha output: $out_wrap" >&2; exit 1
}
printf "distributionUrl=https\\://services.gradle.org/distributions/gradle-9.9.0-bin.zip\ndistributionSha256Sum=not-a-sha\n" \
  > "$repo_wrap/gradle/wrapper/gradle-wrapper.properties"
set +e
out_wrap="$(check_gradle_wrapper_sha "$repo_wrap" 2>&1)"
rc_wrap=$?
set -e
(( rc_wrap != 0 )) || { echo "FAIL: malformed wrapper sha must fail" >&2; exit 1; }
[[ "$out_wrap" == *"not a sha256"* ]] || {
  echo "FAIL: unexpected malformed-sha output: $out_wrap" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 9. Repositories without the surface under check must SKIP, not fail: the
#    guard is shared by repos in different shapes.
# ---------------------------------------------------------------------------
repo_plain="$tmp_dir/repo-plain"
make_repo "$repo_plain" "$(base_policy)"
out_plain="$(check_gradle_wrapper_sha "$repo_plain")"
[[ "$out_plain" == *"SKIP: no gradle wrapper properties"* ]] || {
  echo "FAIL: wrapper check should skip: $out_plain" >&2; exit 1
}
out_plain="$(check_gitlab_ci_lint "$repo_plain")"
[[ "$out_plain" == *"SKIP: no .gitlab-ci.yml"* ]] || {
  echo "FAIL: lint check should skip: $out_plain" >&2; exit 1
}
mkdir -p "$repo_plain/gradle/wrapper" "$repo_plain/.github"
printf "distributionUrl=https\\://services.gradle.org/distributions/gradle-9.9.0-bin.zip\ndistributionSha256Sum=0b00b0ffe07c4d4789c12d4935a44a7057d55774b7540bd4a3f76f336deb177a\n" \
  > "$repo_plain/gradle/wrapper/gradle-wrapper.properties"
printf "stages: [build]\n" > "$repo_plain/.gitlab-ci.yml"
unset GITLAB_TOKEN CI_JOB_TOKEN
out_plain="$(unset GITLAB_TOKEN CI_JOB_TOKEN; check_gitlab_ci_lint "$repo_plain")"
[[ "$out_plain" == *"SKIP: GitLab CI lint needs"* ]] || {
  echo "FAIL: lint without a token should skip: $out_plain" >&2; exit 1
}
out_plain="$(check_toolkit_pin "$repo_plain")"
[[ "$out_plain" == *"SKIP: no toolkit pin surfaces"* ]] || {
  echo "FAIL: toolkit pin should skip: $out_plain" >&2; exit 1
}
out_plain="$(check_submodule_pointers "$repo_plain")"
[[ "$out_plain" == *"SKIP: no submodules"* ]] || {
  echo "FAIL: pointer check should skip: $out_plain" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 10. The kill switches honour the MAGISK_RELEASE_REQUIRE_* convention.
# ---------------------------------------------------------------------------
set +e
off_out="$(MAGISK_RELEASE_REQUIRE_WRAPPER_SHA=false check_release_guard "$repo_wrap" v3.3.1 2>&1)"
off_rc=$?
on_out="$(check_release_guard "$repo_wrap" v3.3.1 2>&1)"
on_rc=$?
set -e
(( off_rc == 0 )) || { echo "FAIL: kill switch must let the guard pass: $off_out" >&2; exit 1; }
(( on_rc != 0 )) || { echo "FAIL: guard must fail on a stale wrapper sha" >&2; exit 1; }
[[ "$on_out" == *"not a sha256"* ]] || {
  echo "FAIL: unexpected guard output: $on_out" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 11. The issue-link check rides along in the guard through the renderer's
#     resolution ladder: lenient (warning-only) by default and outside CI,
#     strict inside CI or when MAGISK_RELEASE_ISSUE_LINK_STRICT forces it,
#     where a confirmed-dead reference flips the guard's verdict.
# ---------------------------------------------------------------------------
repo_issue="$tmp_dir/repo-issue"
make_repo "$repo_issue" "$(base_policy)"
export MAGISK_RELEASE_POLICY_FILE="$repo_issue/scripts/config/release-policy.json"

# The fixture section has no issue tokens: the check announces a PASS in a
# full guard run without changing any other output.
out_issue="$(check_release_guard "$repo_issue" v3.3.1)"
[[ "$out_issue" == *"PASS: issue-link check: no issue references"* ]] || {
  echo "FAIL: issue-link check did not run inside the guard: $out_issue" >&2; exit 1
}

# A section with tokens: resolution follows the renderer ladder and network
# answers only ever produce WARN lines — the guard itself stays green.
mkdir -p "$tmp_dir/stubbin"
cat > "$tmp_dir/stubbin/curl" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in http*) printf '404'; exit 0 ;; esac
done
printf '000'
STUB
chmod +x "$tmp_dir/stubbin/curl"
cat > "$repo_issue/docs/CHANGELOG.md" <<'MD'
## [v3.3.1] - 2027-01-01

- 版本：`versionCode 331` · `versionName 3.3.1`
- fix things. #301

---

## [v3.3.0] - 2026-12-01

- 版本：`versionCode 330` · `versionName 3.3.0`
MD
out_issue="$(PATH="$tmp_dir/stubbin:$PATH" MAGISK_RELEASE_ISSUE_LINK_STRICT=off \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo check_issue_links "$repo_issue" v3.3.1 2>&1)"
[[ "$out_issue" == *"WARN: #301 -> https://github.com/example/demo/issues/301: not found on GitHub"* ]] || {
  echo "FAIL: issue-link warn path: $out_issue" >&2; exit 1
}
out_issue="$(PATH="$tmp_dir/stubbin:$PATH" MAGISK_RELEASE_ISSUE_LINK_STRICT=off \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo check_release_guard "$repo_issue" v3.3.1 2>&1)"
[[ "$out_issue" == *"WARN: #301"* ]] || {
  echo "FAIL: issue-link warning missing from the guard run: $out_issue" >&2; exit 1
}
[[ "$out_issue" == *"Release guard passed"* ]] || {
  echo "FAIL: issue-link warnings must not fail the guard: $out_issue" >&2; exit 1
}

# Strict on: the same fixture flips the guard, loudly, and the
# MAGISK_RELEASE_REQUIRE_ISSUE_LINKS kill switch can still take the check out.
set +e
out_issue_strict="$(PATH="$tmp_dir/stubbin:$PATH" MAGISK_RELEASE_ISSUE_LINK_STRICT=1 \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo \
  check_release_guard "$repo_issue" v3.3.1 2>&1)"
rc_issue_strict=$?
set -e
(( rc_issue_strict != 0 )) || {
  echo "FAIL: strict guard must fail on a confirmed-dead reference" >&2; exit 1
}
[[ "$out_issue_strict" == *"DEAD: #301"* ]] || {
  echo "FAIL: strict verdict line missing: $out_issue_strict" >&2; exit 1
}
[[ "$out_issue_strict" == *"issue-link strict gate tripped"* ]] || {
  echo "FAIL: guard FAIL attribution missing: $out_issue_strict" >&2; exit 1
}
out_issue_off="$(MAGISK_RELEASE_REQUIRE_ISSUE_LINKS=false PATH="$tmp_dir/stubbin:$PATH" \
  MAGISK_RELEASE_ISSUE_LINK_STRICT=1 MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo \
  check_release_guard "$repo_issue" v3.3.1 2>&1)"
[[ "$out_issue_off" == *"Release guard passed"* ]] || {
  echo "FAIL: kill switch must take the issue-link check out: $out_issue_off" >&2; exit 1
}

# No changelog surface: SKIP, not noise.
repo_bare="$tmp_dir/repo-bare-issue"
make_repo "$repo_bare" "$(base_policy)"
rm -f "$repo_bare/docs/CHANGELOG.md"
out_issue="$(check_issue_links "$repo_bare" v3.3.1 2>&1)"
[[ "$out_issue" == *"SKIP: issue-link check has no changelog"* ]] || {
  echo "FAIL: missing changelog should skip: $out_issue" >&2; exit 1
}

# ---------------------------------------------------------------------------
# 11c. Declaration delivery: the GitHub release leg runs this guard without
#      GitLab's variable injection, so when env leaves the keys empty the
#      declarations must be read out of the checkout's .gitlab-ci.yml; where
#      injection happened, env still wins per key. A probe-recording curl
#      stub proves which URL the checker was actually pointed at.
# ---------------------------------------------------------------------------
rec_probe_log="$state_dir/probed-urls"
mkdir -p "$tmp_dir/recstub"
# Unquoted heredoc on purpose: $rec_probe_log is baked in now, everything
# escaped stays for the stub to evaluate at call time.
cat > "$tmp_dir/recstub/curl" <<STUB
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    http*)
      printf '%s\n' "\$arg" >> "$rec_probe_log"
      case "\$arg" in
        *declared-project*|*pinned-target*|*env-project*) printf '200' ;;
        *) printf '404' ;;
      esac
      exit 0 ;;
  esac
done
printf '000'
STUB
chmod +x "$tmp_dir/recstub/curl"

unset MAGISK_TELEGRAM_ISSUE_BASE MAGISK_TELEGRAM_ISSUE_LINKS
unset MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY

cat > "$repo_issue/.gitlab-ci.yml" <<'YML'
variables:
  MAGISK_TELEGRAM_ISSUE_BASE: "https://gitlab.com/example/declared-project"
YML
: > "$rec_probe_log"
out_issue="$(PATH="$tmp_dir/recstub:$PATH" MAGISK_RELEASE_ISSUE_LINK_STRICT=1 \
  check_issue_links "$repo_issue" v3.3.1 2>&1)" || {
  echo "FAIL: base declared only in .gitlab-ci.yml must satisfy strict: $out_issue" >&2; exit 1; }
[[ "$out_issue" == *"issue-link declarations read from"* ]] || {
  echo "FAIL: file fallback not announced: $out_issue" >&2; exit 1; }
[[ "$out_issue" == *"OK: #301 -> https://gitlab.com/example/declared-project/-/issues/301"* ]] || {
  echo "FAIL: declared base not used for resolution: $out_issue" >&2; exit 1; }
# The probe goes out as the tracker's API URL (the probe module rewrites web
# URLs), so that is what the recorder sees.
grep -q 'gitlab.com/api/v4/projects/example%2Fdeclared-project/issues/301' "$rec_probe_log" || {
  echo "FAIL: checker probed the wrong URL: $(cat "$rec_probe_log")" >&2; exit 1; }

# A number pinned in the file skips the base ladder and is probed at the
# pinned target instead.
cat > "$repo_issue/.gitlab-ci.yml" <<'YML'
variables:
  MAGISK_TELEGRAM_ISSUE_LINKS: "301=https://gitlab.com/example/pinned-target/-/issues/301"
YML
: > "$rec_probe_log"
out_issue="$(PATH="$tmp_dir/recstub:$PATH" MAGISK_RELEASE_ISSUE_LINK_STRICT=1 \
  check_issue_links "$repo_issue" v3.3.1 2>&1)" || {
  echo "FAIL: pin declared only in .gitlab-ci.yml must satisfy strict: $out_issue" >&2; exit 1; }
[[ "$out_issue" == *"OK: #301 -> https://gitlab.com/example/pinned-target/-/issues/301"* ]] || {
  echo "FAIL: declared pin not used for resolution: $out_issue" >&2; exit 1; }
grep -q 'gitlab.com/api/v4/projects/example%2Fpinned-target/issues/301' "$rec_probe_log" || {
  echo "FAIL: pinned URL not probed: $(cat "$rec_probe_log")" >&2; exit 1; }

# The injected environment wins per key: with the base set in env the file's
# base must not be consulted, so the probe goes to the env URL only.
cat > "$repo_issue/.gitlab-ci.yml" <<'YML'
variables:
  MAGISK_TELEGRAM_ISSUE_BASE: "https://gitlab.com/example/declared-project"
YML
: > "$rec_probe_log"
out_issue="$(PATH="$tmp_dir/recstub:$PATH" MAGISK_RELEASE_ISSUE_LINK_STRICT=1 \
  MAGISK_TELEGRAM_ISSUE_BASE=https://gitlab.com/example/env-project \
  check_issue_links "$repo_issue" v3.3.1 2>&1)" || true
grep -q 'gitlab.com/api/v4/projects/example%2Fenv-project/issues/301' "$rec_probe_log" || {
  echo "FAIL: env base was not the one probed: $(cat "$rec_probe_log")" >&2; exit 1; }
if grep -q 'example%2Fdeclared-project' "$rec_probe_log"; then
  echo "FAIL: file base leaked while env declared a base: $(cat "$rec_probe_log")" >&2; exit 1
fi
rm -f "$repo_issue/.gitlab-ci.yml"

# ---------------------------------------------------------------------------
# 15. Preflight shape gates (27.1.0 lessons): the released changelog section
#     must be dated, every whatsnew must mention the shipped version, and the
#     tag tip must be the finalize commit. The shared fixtures are not git
#     repos, so finalize-tip SKIPs everywhere earlier; this case builds a
#     real git repo and exercises all three gates plus their kill switches.
# ---------------------------------------------------------------------------
repo_shape="$tmp_dir/repo-shape"
make_repo "$repo_shape" "$(base_policy)"
command git init -q "$repo_shape"
command git -C "$repo_shape" config user.email guard-test@invalid
command git -C "$repo_shape" config user.name guard-test
command git -C "$repo_shape" add -A
command git -C "$repo_shape" commit -q -m 'docs(release): finalize v3.3.1 notes'

export MAGISK_RELEASE_POLICY_FILE="$repo_shape/scripts/config/release-policy.json"
export MAGISK_RELEASE_REQUIRE_TOOLKIT_PIN=false
export MAGISK_RELEASE_REQUIRE_SUBMODULE_POINTERS=false
export MAGISK_RELEASE_REQUIRE_WRAPPER_SHA=false
export MAGISK_RELEASE_REQUIRE_CI_LINT=false
export MAGISK_RELEASE_REQUIRE_ISSUE_LINKS=false

set +e
out_shape="$(check_release_guard "$repo_shape" v3.3.1)"
rc_shape=$?
set -e
[[ $rc_shape -eq 0 ]] || { echo "FAIL: a finalized shape must pass the guard: $out_shape" >&2; exit 1; }
printf '%s\n' "$out_shape" | grep -q '^PASS: changelog section for v3.3.1 is dated' || {
  echo "FAIL: dated-header PASS missing: $out_shape" >&2; exit 1; }
printf '%s\n' "$out_shape" | grep -q '^PASS: release tip is the finalize commit for v3.3.1' || {
  echo "FAIL: finalize-tip PASS missing: $out_shape" >&2; exit 1; }

# 15a. Undated changelog header fails; the kill switch takes the rule out.
sed -i -e 's/^## \[v3\.3\.1\] - [0-9-]*$/## [v3.3.1]/' "$repo_shape/docs/CHANGELOG.md"
set +e
out_nodate="$(check_release_guard "$repo_shape" v3.3.1)"
rc_nodate=$?
set -e
[[ $rc_nodate -ne 0 ]] || { echo "FAIL: undated changelog header must fail: $out_nodate" >&2; exit 1; }
printf '%s\n' "$out_nodate" | grep -q 'must carry the release date' || {
  echo "FAIL: date rule not named: $out_nodate" >&2; exit 1; }
export MAGISK_RELEASE_REQUIRE_CHANGELOG_DATE=false
set +e
out_nodate_off="$(check_release_guard "$repo_shape" v3.3.1)"
rc_nodate_off=$?
set -e
[[ $rc_nodate_off -eq 0 ]] || { echo "FAIL: changelog-date kill switch not honoured: $out_nodate_off" >&2; exit 1; }
unset MAGISK_RELEASE_REQUIRE_CHANGELOG_DATE
sed -i -e 's/^## \[v3\.3\.1\]$/## [v3.3.1] - 2027-01-01/' "$repo_shape/docs/CHANGELOG.md"

# 15b. A whatsnew that never names the version fails; the kill switch frees it.
printf 'bug fixes\n' > "$repo_shape/distribution/whatsnew/whatsnew-en-US"
set +e
out_wn="$(check_release_guard "$repo_shape" v3.3.1)"
rc_wn=$?
set -e
[[ $rc_wn -ne 0 ]] || { echo "FAIL: versionless whatsnew must fail: $out_wn" >&2; exit 1; }
printf '%s\n' "$out_wn" | grep -q 'never mentions version 3.3.1' || {
  echo "FAIL: whatsnew version rule not named: $out_wn" >&2; exit 1; }
export MAGISK_RELEASE_REQUIRE_WHATSNEW_VERSION_LINE=false
set +e
out_wn_off="$(check_release_guard "$repo_shape" v3.3.1)"
rc_wn_off=$?
set -e
[[ $rc_wn_off -eq 0 ]] || { echo "FAIL: whatsnew kill switch not honoured: $out_wn_off" >&2; exit 1; }
unset MAGISK_RELEASE_REQUIRE_WHATSNEW_VERSION_LINE
printf 'bug fixes for 3.3.1\n' > "$repo_shape/distribution/whatsnew/whatsnew-en-US"

# 15c. A tip that is not the finalize commit fails; the kill switch frees it.
command git -C "$repo_shape" commit -q --allow-empty -m 'chore: unrelated thing'
set +e
out_tip="$(check_release_guard "$repo_shape" v3.3.1)"
rc_tip=$?
set -e
[[ $rc_tip -ne 0 ]] || { echo "FAIL: non-finalize tip must fail: $out_tip" >&2; exit 1; }
printf '%s\n' "$out_tip" | grep -q "release tip must be 'docs(release): finalize v3.3.1" || {
  echo "FAIL: finalize-tip rule not named: $out_tip" >&2; exit 1; }
export MAGISK_RELEASE_REQUIRE_FINALIZE_TIP=false
set +e
out_tip_off="$(check_release_guard "$repo_shape" v3.3.1)"
rc_tip_off=$?
set -e
[[ $rc_tip_off -eq 0 ]] || { echo "FAIL: finalize-tip kill switch not honoured: $out_tip_off" >&2; exit 1; }
unset MAGISK_RELEASE_REQUIRE_FINALIZE_TIP

# Restoring the finalize tip turns the whole guard green again.
command git -C "$repo_shape" commit -q --allow-empty -m 'docs(release): finalize v3.3.1 notes'
set +e
out_shape2="$(check_release_guard "$repo_shape" v3.3.1)"
rc_shape2=$?
set -e
[[ $rc_shape2 -eq 0 ]] || { echo "FAIL: restored shape must pass again: $out_shape2" >&2; exit 1; }

unset MAGISK_RELEASE_REQUIRE_TOOLKIT_PIN
unset MAGISK_RELEASE_REQUIRE_SUBMODULE_POINTERS
unset MAGISK_RELEASE_REQUIRE_WRAPPER_SHA
unset MAGISK_RELEASE_REQUIRE_CI_LINT
unset MAGISK_RELEASE_REQUIRE_ISSUE_LINKS

echo "Release guard new-check tests passed"

