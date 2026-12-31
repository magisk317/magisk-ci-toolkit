#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
helper="$root_dir/ci/today_version_name.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3 (expected '$1', got '$2')"; }

[[ -x "$helper" ]] || fail "helper is not executable"

# Shape: yy.m.d with no zero padding -- 27.1.5, never 27.01.05.
output="$("$helper")"
[[ "$output" =~ ^[0-9]{2}\.[1-9]?[0-9]\.[1-9]?[0-9]$ ]] \
  || fail "unexpected versionName shape: '$output'"

# The helper's whole contract is the Asia/Shanghai clock; compare against the
# same expression evaluated here at call time.
expected="$(TZ=Asia/Shanghai date +%y.%-m.%-d)"
assert_eq "$expected" "$output" "Asia/Shanghai today"

echo "today_version_name tests passed"
