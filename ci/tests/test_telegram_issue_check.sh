#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
checker="$script_dir/../telegram_issue_check.py"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/docs"

# Token-aware stub curl: unauthenticated GitHub API calls answer 000 (the
# degradation the checker must survive), authenticated ones answer per issue.
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_STUB_LOG"
url=""
has_auth=false
for arg in "$@"; do
  case "$arg" in
    http*) url="$arg" ;;
    Authorization:*) has_auth=true ;;
  esac
done
case "$url" in
  *api.github.com*)
    if [[ "$has_auth" != true ]]; then printf '000'; exit 0; fi
    case "$url" in
      *"/issues/274") printf '200' ;;
      *"/issues/275") printf '404' ;;
      *) printf '000' ;;
    esac
    ;;
  *"/issues/274") printf '200' ;;
  *"/issues/275") printf '404' ;;
  *) printf '000' ;;
esac
STUB
chmod +x "$work/bin/curl"

changelog="$work/repo/docs/CHANGELOG.md"
cat > "$changelog" <<'MD'
# Changelog

## [v1.1.5] - 2026-11-28
- `[fix]` broken things. #274 #275
> Full Changelog: https://gitlab.com/magisk3171/demo/-/compare/v1.1.4...v1.1.5

## [v1.1.4] - 2026-11-01
- `[feat]` old stuff. #999
MD

export PATH="$work/bin:$PATH"
export CURL_STUB_LOG="$work/curl.log"
: > "$CURL_STUB_LOG"
# The legacy cases below pin the lenient contract regardless of the CI
# variable of the shell that happens to run this test suite.
export MAGISK_RELEASE_ISSUE_LINK_STRICT=off

# 1) OK + WARN paths over a GitHub base, exit 0 regardless of warnings.
out="$(GITHUB_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v1.1.5 \
  --project-url 'https://gitlab.com/magisk3171/demo' \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
printf '%s\n' "$out" | grep -q '^OK: #274 -> https://github.com/example/demo/issues/274$' \
  || { echo "FAIL: expected OK for #274: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^WARN: #275 -> https://github.com/example/demo/issues/275: not found on GitHub$' \
  || { echo "FAIL: expected WARN for #275: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^Issue-link check: 1 ok, 1 warnings, 0 skipped (non-blocking)$' \
  || { echo "FAIL: expected summary line: $out" >&2; exit 1; }
python3 "$checker" --changelog "$changelog" --tag v1.1.5 \
  --project-url 'https://gitlab.com/magisk3171/demo' \
  --issue-base 'https://github.com/example/demo' --timeout 1 >/dev/null \
  || { echo "FAIL: checker exited non-zero on warnings" >&2; exit 1; }

# 2) The stub really saw the GitHub API URL, with a bearer token when set.
grep -q 'https://api.github.com/repos/example/demo/issues/274' "$CURL_STUB_LOG" \
  || { echo "FAIL: GitHub API was not queried: $(cat "$CURL_STUB_LOG")" >&2; exit 1; }
rm -f "$CURL_STUB_LOG"; : > "$CURL_STUB_LOG"
env -u GITHUB_TOKEN -u GITHUB_PAT -u GH_TOKEN GITHUB_RELEASE_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v1.1.5 \
  --issue-base 'https://github.com/example/demo' --timeout 1 >/dev/null
grep -q 'Authorization: Bearer stub-token' "$CURL_STUB_LOG" \
  || { echo "FAIL: token was not sent: $(cat "$CURL_STUB_LOG")" >&2; exit 1; }

# 3) Explicit cross-project mapping wins over the base and is what gets checked.
rm -f "$CURL_STUB_LOG"; : > "$CURL_STUB_LOG"
GITHUB_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v1.1.5 \
  --issue-base 'https://github.com/example/demo' \
  --issue-links '275=https://github.com/example/xsc/issues/275' --timeout 1 >/dev/null
grep -q 'https://api.github.com/repos/example/xsc/issues/275' "$CURL_STUB_LOG" \
  || { echo "FAIL: mapping did not re-route the check: $(cat "$CURL_STUB_LOG")" >&2; exit 1; }

# 4) Token-less GitHub calls degrade to a WARN skip, never a failure.
out="$(env -u GITHUB_TOKEN -u GITHUB_PAT -u GITHUB_RELEASE_TOKEN -u GH_TOKEN \
  python3 "$checker" --changelog "$changelog" --tag v1.1.5 \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
printf '%s\n' "$out" | grep -q 'unreachable (no token or network)' \
  || { echo "FAIL: expected unreachable degrade: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^Issue-link check:' \
  || { echo "FAIL: checker omitted its summary line: $out" >&2; exit 1; }

# 5) Missing changelog and missing section are SKIPs, exit 0.
out="$(python3 "$checker" --changelog "$work/none.md" --tag v1.1.5)"
printf '%s\n' "$out" | grep -q '^SKIP:' || { echo "FAIL: missing changelog should skip: $out" >&2; exit 1; }
out="$(python3 "$checker" --changelog "$changelog" --tag v9.9.9)"
printf '%s\n' "$out" | grep -qF "no '## [v9.9.9]' section" \
  || { echo "FAIL: missing section should skip: $out" >&2; exit 1; }
python3 "$checker" --changelog "$changelog" --tag v1.1.4 >/dev/null \
  || { echo "FAIL: warnings in a real section must keep exit 0" >&2; exit 1; }

# 6) A section with no issue tokens is a PASS.
cat > "$changelog" <<'MD'
## [v1.2.0] - 2026-11-28
- `[feat]` plain notes only.
MD
out="$(python3 "$checker" --changelog "$changelog" --tag v1.2.0)"
printf '%s\n' "$out" | grep -q '^PASS: issue-link check: no issue references' \
  || { echo "FAIL: token-free section should pass: $out" >&2; exit 1; }

# 7) Nothing configured at all: unresolved tokens are WARNs, exit 0.
cat > "$changelog" <<'MD'
## [v1.3.0] - 2026-11-28
- `[fix]` something. #301
MD
out="$(env -u CI_PROJECT_URL -u MAGISK_TELEGRAM_ISSUE_BASE -u MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY \
  -u MAGISK_TELEGRAM_ISSUE_LINKS python3 "$checker" --changelog "$changelog" --tag v1.3.0)"
printf '%s\n' "$out" | grep -q '^WARN: #301 has no issue base, mapping or CI_PROJECT_URL' \
  || { echo "FAIL: unresolved token should warn: $out" >&2; exit 1; }

# 8) Strict on: a 404 becomes a DEAD verdict and fails the run (exit 1).
cat > "$changelog" <<'MD'
## [v2.0.0] - 2026-12-01
- `[fix]` broken thing. #274 #275
MD
set +e
out="$(env MAGISK_RELEASE_ISSUE_LINK_STRICT=1 GITHUB_TOKEN=stub-token python3 "$checker" \
  --changelog "$changelog" --tag v2.0.0 \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 1 ]] || { echo "FAIL: strict 404 must exit 1, got $rc: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^DEAD: #275 -> https://github.com/example/demo/issues/275: not found on GitHub$' \
  || { echo "FAIL: strict mode must print a DEAD verdict: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^Issue-link check: 1 ok, 1 warnings, 0 skipped (strict: 1 dead, 0 ambiguous)$' \
  || { echo "FAIL: strict summary missing: $out" >&2; exit 1; }

# 9) Auto strictness: CI=true alone trips the gate (no explicit env needed).
set +e
out="$(env -u MAGISK_RELEASE_ISSUE_LINK_STRICT CI=true GITHUB_TOKEN=stub-token python3 "$checker" \
  --changelog "$changelog" --tag v2.0.0 \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 1 ]] || { echo "FAIL: CI auto-strict must exit 1, got $rc: $out" >&2; exit 1; }

# 10) Strict never blocks on UNVERIFIED: no token -> 000 -> exit 0.
set +e
out="$(env -u MAGISK_RELEASE_ISSUE_LINK_STRICT \
  -u GITHUB_TOKEN -u GITHUB_PAT -u GITHUB_RELEASE_TOKEN -u GH_TOKEN \
  CI=true python3 "$checker" \
  --changelog "$changelog" --tag v2.0.0 \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: unverifiable must not fail strict, got $rc: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'unreachable (no token or network)' \
  || { echo "FAIL: expected unverifiable WARN: $out" >&2; exit 1; }

# 11) Precedence: the CLI flag outranks the environment; lenient env outranks CI.
set +e
out="$(env MAGISK_RELEASE_ISSUE_LINK_STRICT=1 GITHUB_TOKEN=stub-token python3 "$checker" \
  --changelog "$changelog" --tag v2.0.0 --strict off \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: --strict off must outrank strict env, got $rc: $out" >&2; exit 1; }
set +e
out="$(env CI=true MAGISK_RELEASE_ISSUE_LINK_STRICT=0 GITHUB_TOKEN=stub-token python3 "$checker" \
  --changelog "$changelog" --tag v2.0.0 \
  --issue-base 'https://github.com/example/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: strict env must outrank CI auto, got $rc: $out" >&2; exit 1; }

# 12) Ambiguity advisory: bare #274 resolved via the undeclared GitHub channel
# default, and the stub says the GitLab project carries it too -> WARN naming
# both URLs, exit stays 0 even under strict (advisory is never fatal).
cat > "$changelog" <<'MD'
## [v2.1.0] - 2027-01-01
- `[fix]` ambiguous thing. #274
MD
out="$(env -u MAGISK_TELEGRAM_ISSUE_BASE MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo \
  GITHUB_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v2.1.0 \
  --project-url 'https://gitlab.com/magisk3171/demo' --timeout 1)"
printf '%s\n' "$out" | grep -q '^WARN: #274 exists on both trackers; rendered https://github.com/example/demo/issues/274 but https://gitlab.com/magisk3171/demo/-/issues/274 also exists' \
  || { echo "FAIL: ambiguity advisory missing: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^Issue-link check: 1 ok, 1 warnings, 0 skipped (non-blocking)$' \
  || { echo "FAIL: ambiguity must count as one warning: $out" >&2; exit 1; }
set +e
out="$(env -u MAGISK_TELEGRAM_ISSUE_BASE -u MAGISK_RELEASE_ISSUE_LINK_STRICT \
  -u MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS CI=true \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo \
  GITHUB_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v2.1.0 \
  --project-url 'https://gitlab.com/magisk3171/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 1 ]] || { echo "FAIL: strict must fail on both-trackers ambiguity, got $rc: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^AMBIGUOUS: #274 exists on both trackers' \
  || { echo "FAIL: AMBIGUOUS verdict line missing: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q '^Issue-link check: 1 ok, 1 warnings, 0 skipped (strict: 0 dead, 1 ambiguous)$' \
  || { echo "FAIL: ambiguous summary missing: $out" >&2; exit 1; }

# 12b) The sanctioned pass-through: same strict run, ambiguity explicitly
# accepted via environment, and again via the CLI flag outranking a strict env.
set +e
out="$(env -u MAGISK_TELEGRAM_ISSUE_BASE -u MAGISK_RELEASE_ISSUE_LINK_STRICT CI=true \
  MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS=1 \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo \
  GITHUB_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v2.1.0 \
  --project-url 'https://gitlab.com/magisk3171/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: allow env must pass the ambiguity gate, got $rc: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'ambiguity explicitly allowed' \
  || { echo "FAIL: allowed annotation missing: $out" >&2; exit 1; }
set +e
out="$(env -u MAGISK_TELEGRAM_ISSUE_BASE -u MAGISK_RELEASE_ISSUE_LINK_STRICT \
  -u MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS CI=true \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo \
  GITHUB_TOKEN=stub-token python3 "$checker" --changelog "$changelog" --tag v2.1.0 \
  --allow-ambiguous on --project-url 'https://gitlab.com/magisk3171/demo' --timeout 1)"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: --allow-ambiguous must pass, got $rc: $out" >&2; exit 1; }

# 13) A declared base (GitHub-side declaration) silences the advisory.
out="$(env -u MAGISK_TELEGRAM_ISSUE_BASE MAGISK_RELEASE_ISSUE_LINK_STRICT=off \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo GITHUB_TOKEN=stub-token \
  python3 "$checker" --changelog "$changelog" --tag v2.1.0 \
  --issue-base 'https://github.com/example/demo' \
  --project-url 'https://gitlab.com/magisk3171/demo' --timeout 1)"
if printf '%s\n' "$out" | grep -q 'exists on both trackers'; then
  echo "FAIL: declared base must silence the advisory: $out" >&2; exit 1
fi

# 14) An explicit pin silences the advisory for that number.
out="$(env -u MAGISK_TELEGRAM_ISSUE_BASE \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY=example/demo GITHUB_TOKEN=stub-token \
  python3 "$checker" --changelog "$changelog" --tag v2.1.0 \
  --issue-links '274=https://github.com/example/demo/issues/274' \
  --project-url 'https://gitlab.com/magisk3171/demo' --timeout 1)"
if printf '%s\n' "$out" | grep -q 'exists on both trackers'; then
  echo "FAIL: pinned number must not be flagged ambiguous: $out" >&2; exit 1
fi

echo 'Telegram issue-link checker tests passed'
