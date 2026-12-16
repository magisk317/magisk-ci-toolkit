#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
renderer="$script_dir/../telegram_issue_links.py"

assert_render() {
  local expected="$1"
  shift
  local actual
  actual="$(printf 'Fix #123 and #275.\n' | env "$@" python3 "$renderer")"
  [[ "$actual" == "$expected" ]] || {
    printf 'expected: %s\nactual:   %s\n' "$expected" "$actual" >&2
    exit 1
  }
}

# Historical fallback: no base configured, CI_PROJECT_URL decides.
assert_render \
  'Fix <a href="https://gitlab.com/example/project/-/issues/123">#123</a> and <a href="https://gitlab.com/example/project/-/issues/275">#275</a>.' \
  CI_PROJECT_URL='https://gitlab.com/example/project'

# Channel default derived from the GitHub release repository (zero-config path).
assert_render \
  'Fix <a href="https://github.com/example/demo/issues/123">#123</a> and <a href="https://github.com/example/demo/issues/275">#275</a>.' \
  CI_PROJECT_URL='https://gitlab.com/example/project' \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo'

# Explicit MAGISK_TELEGRAM_ISSUE_BASE outranks the derived repository.
assert_render \
  'Fix <a href="https://github.com/example/other/issues/123">#123</a> and <a href="https://github.com/example/other/issues/275">#275</a>.' \
  MAGISK_TELEGRAM_ISSUE_BASE='https://github.com/example/other/' \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo'

# A GitLab-shaped base keeps the /-/issues/ shape.
assert_render \
  'Fix <a href="https://gitlab.example.dev/group/proj/-/issues/123">#123</a> and <a href="https://gitlab.example.dev/group/proj/-/issues/275">#275</a>.' \
  MAGISK_TELEGRAM_ISSUE_BASE='https://gitlab.example.dev/group/proj'

# Explicit per-issue mappings outrank every base (the cross-project escape hatch).
assert_render \
  'Fix <a href="https://github.com/example/demo/issues/123">#123</a> and <a href="https://github.com/example/xsc/issues/275">#275</a>.' \
  MAGISK_TELEGRAM_ISSUE_LINKS='275=https://github.com/example/xsc/issues/275' \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo'

# Mixed content stays escaped.
actual="$(printf 'Fix #123, XSC #275, <tag> & value; #0 #123abc abc#123 /#456\n' | \
  CI_PROJECT_URL='https://gitlab.com/example/project' \
  MAGISK_TELEGRAM_ISSUE_LINKS='275=https://github.com/example/xsc/issues/275' \
  python3 "$renderer")"
expected='Fix <a href="https://gitlab.com/example/project/-/issues/123">#123</a>, XSC <a href="https://github.com/example/xsc/issues/275">#275</a>, &lt;tag&gt; &amp; value; #0 #123abc abc#123 /#456'
[[ "$actual" == "$expected" ]] || {
  printf 'expected: %s\nactual:   %s\n' "$expected" "$actual" >&2
  exit 1
}

if printf '#123\n' | CI_PROJECT_URL='http://gitlab.com/example/project' python3 "$renderer" >/dev/null 2>&1; then
  echo 'renderer accepted a non-HTTPS project URL' >&2
  exit 1
fi
if printf '#123\n' | CI_PROJECT_URL='https://gitlab.com/example/project' \
  MAGISK_TELEGRAM_ISSUE_LINKS='123=javascript:alert(1)' python3 "$renderer" >/dev/null 2>&1; then
  echo 'renderer accepted an unsafe explicit issue URL' >&2
  exit 1
fi
if printf '#123\n' | MAGISK_TELEGRAM_ISSUE_BASE='http://github.com/example/demo' python3 "$renderer" >/dev/null 2>&1; then
  echo 'renderer accepted a non-HTTPS issue base' >&2
  exit 1
fi
if printf '#123\n' | env -u CI_PROJECT_URL -u MAGISK_TELEGRAM_ISSUE_BASE -u MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY -u MAGISK_TELEGRAM_ISSUE_LINKS python3 "$renderer" >/dev/null 2>&1; then
  echo 'renderer silently emitted unresolvable issue links' >&2
  exit 1
fi

echo 'Telegram issue link renderer tests passed'
