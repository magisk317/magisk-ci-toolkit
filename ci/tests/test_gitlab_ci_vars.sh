#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
parser="$root_dir/ci/gitlab_ci_vars.py"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

run() {
  python3 "$parser" --file "$tmp_dir/.gitlab-ci.yml" "$@"
}

# The fixture mirrors the fleet style: include list, then a column-zero
# variables block with quoted scalars and own-line comments, then other
# column-zero keys, then a job whose variables shadow a global name.
cat > "$tmp_dir/.gitlab-ci.yml" <<'YML'
include:
  - project: acme/shared/toolkit
    ref: "0123456789abcdef0123456789abcdef01234567"
    file: /.gitlab/ci/android.yml

stages:
  - build

variables:
  # comment lines are skipped
  MAGISK_TELEGRAM_ISSUE_BASE: "https://gitlab.com/acme/declared"
  MAGISK_TELEGRAM_ISSUE_LINKS: "301=https://gitlab.com/acme/declared/-/issues/301,302=https://github.com/acme/mirror/issues/302"
  PLAIN_VALUE: bare-token
  SINGLE_QUOTED: 'single'
  BLOCK_STYLE: |-
    not a scalar
  # a trailing comment right before the block ends
workflow:
  rules:
    - if: '$CI_COMMIT_BRANCH'

build-job:
  variables:
    MAGISK_TELEGRAM_ISSUE_BASE: "https://example.com/job-scoped-must-stay-invisible"
    JOB_ONLY: "invisible too"
YML

out="$(run --key MAGISK_TELEGRAM_ISSUE_BASE --key MAGISK_TELEGRAM_ISSUE_LINKS --key MISSING_KEY)"
want="$(printf '%s\n%s' \
  'MAGISK_TELEGRAM_ISSUE_BASE=https://gitlab.com/acme/declared' \
  'MAGISK_TELEGRAM_ISSUE_LINKS=301=https://gitlab.com/acme/declared/-/issues/301,302=https://github.com/acme/mirror/issues/302')"
[[ "$out" == "$want" ]] || {
  echo "FAIL: declared scalars not extracted (or a missing key printed): $out" >&2; exit 1; }

# Quoting: double quotes stripped, single quotes stripped, bare kept, and a
# block-scalar value is skipped entirely (not emitted empty, not emitted
# with the pipe).
out="$(run --key PLAIN_VALUE --key SINGLE_QUOTED --key BLOCK_STYLE)"
want="$(printf '%s\n%s' 'PLAIN_VALUE=bare-token' 'SINGLE_QUOTED=single')"
[[ "$out" == "$want" ]] || {
  echo "FAIL: quoting/block-scalar handling: $out" >&2; exit 1; }

# The block ends at the next column-zero key, so the job-level shadow and
# the job-only variable never surface.
out="$(run --key MAGISK_TELEGRAM_ISSUE_BASE --key JOB_ONLY)"
[[ "$out" == "MAGISK_TELEGRAM_ISSUE_BASE=https://gitlab.com/acme/declared" ]] || {
  echo "FAIL: job-level declaration leaked: $out" >&2; exit 1; }

# No top-level variables block at all: empty output, exit 0.
printf 'stages: [build]\nbuild-job:\n  script: [true]\n' > "$tmp_dir/.gitlab-ci.yml"
out="$(run --key MAGISK_TELEGRAM_ISSUE_BASE)"
[[ -z "$out" ]] || { echo "FAIL: missing block should print nothing: $out" >&2; exit 1; }

# Unreadable file is the only hard error, with the reason on stderr.
set +e
err="$(python3 "$parser" --file "$tmp_dir/no-such-file.yml" --key ANY 2>&1)"
rc=$?
set -e
(( rc == 2 )) || { echo "FAIL: unreadable file should exit 2 (got $rc)" >&2; exit 1; }
[[ "$err" == *"cannot read"* ]] || {
  echo "FAIL: unreadable-file error missing: $err" >&2; exit 1; }

echo "GitLab CI variables parser tests passed"
