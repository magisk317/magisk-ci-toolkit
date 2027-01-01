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

# --- live verification mode (--verify) with a stubbed host -------------------
probe_work="$(mktemp -d)"
mkdir -p "$probe_work/bin"
cat > "$probe_work/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PROBE_STUB_LOG"
url=""
for arg in "$@"; do
  case "$arg" in
    http*) url="$arg" ;;
  esac
done
case "$url" in
  *"/issues/123") printf '200' ;;
  *"/issues/275") printf '410' ;;
  *) printf '000' ;;
esac
STUB
chmod +x "$probe_work/bin/curl"
export PROBE_STUB_LOG="$probe_work/curl.log"
: > "$PROBE_STUB_LOG"
probe_path="$PATH"
export PATH="$probe_work/bin:$PATH"

# Verify + strict: GitHub 410 (absent while pulls are disabled) is DEAD:
# the token is downgraded to plain text and the renderer exits 2.
err="$(mktemp)"
set +e
actual="$(printf 'Fix #123 and #275.\n' | env \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo' \
  MAGISK_TELEGRAM_ISSUE_STRICT=1 python3 "$renderer" --verify 2>"$err")"
rc=$?
set -e
[[ $rc -eq 2 ]] || { echo "FAIL: dead link under strict must exit 2, got $rc" >&2; exit 1; }
[[ "$actual" == 'Fix <a href="https://github.com/example/demo/issues/123">#123</a> and #275.' ]] \
  || { printf 'expected dead token downgraded\nactual:   %s\n' "$actual" >&2; exit 1; }
grep -q '^ISSUE-LINK-DEAD https://github.com/example/demo/issues/275: GitHub returned 410' "$err" \
  || { echo "FAIL: missing ISSUE-LINK-DEAD on stderr: $(cat "$err")" >&2; exit 1; }

# Lenient verify still downgrades confirmed-dead tokens (a dead link is never
# hyperlinked) but keeps exit 0.
set +e
actual="$(printf 'Fix #275.\n' | env \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo' \
  MAGISK_TELEGRAM_ISSUE_STRICT=0 python3 "$renderer" --verify 2>/dev/null)"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: lenient verify must exit 0, got $rc" >&2; exit 1; }
[[ "$actual" == 'Fix #275.' ]] || { echo "FAIL: lenient dead token must be plain: $actual" >&2; exit 1; }

# Unverifiable hosts keep the hyperlink even under strict (infra must never
# rewrite release content on a hiccup) and only report ISSUE-LINK-UNVERIFIED.
err="$(mktemp)"
set +e
actual="$(printf 'Fix #777.\n' | env \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo' \
  MAGISK_TELEGRAM_ISSUE_STRICT=1 python3 "$renderer" --verify 2>"$err")"
rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "FAIL: unverifiable must keep exit 0, got $rc" >&2; exit 1; }
[[ "$actual" == 'Fix <a href="https://github.com/example/demo/issues/777">#777</a>.' ]] \
  || { echo "FAIL: unverifiable token must keep its link: $actual" >&2; exit 1; }
grep -q '^ISSUE-LINK-UNVERIFIED https://github.com/example/demo/issues/777' "$err" \
  || { echo "FAIL: missing ISSUE-LINK-UNVERIFIED on stderr: $(cat "$err")" >&2; exit 1; }

# Without --verify nothing is probed at all (legacy behaviour untouched).
: > "$PROBE_STUB_LOG"
actual="$(printf 'Fix #275.\n' | env \
  MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY='example/demo' \
  MAGISK_TELEGRAM_ISSUE_STRICT=1 python3 "$renderer")"
[[ "$actual" == 'Fix <a href="https://github.com/example/demo/issues/275">#275</a>.' ]] \
  || { echo "FAIL: without --verify the link must stay: $actual" >&2; exit 1; }
[[ ! -s "$PROBE_STUB_LOG" ]] || { echo "FAIL: without --verify curl must not run: $(cat "$PROBE_STUB_LOG")" >&2; exit 1; }

rm -rf "$probe_work" "$err"
export PATH="$probe_path"

echo 'Telegram issue link renderer tests passed'
