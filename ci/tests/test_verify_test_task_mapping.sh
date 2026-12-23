#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
guard="$root_dir/ci/verify_test_task_mapping.py"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

repo="$tmp_dir/repo"
mkdir -p "$repo/app/src/test" "$repo/phantom/src/test"
printf 'plugins { id("com.example.app") }\n' > "$repo/build.gradle.kts"
printf 'plugins { id("com.example.lib") }\n' > "$repo/app/build.gradle.kts"
printf 'class FooTest\n' > "$repo/app/src/test/FooTest.kt"
printf 'plugins { id("com.example.lib") }\n' > "$repo/phantom/build.gradle.kts"
printf 'class BarTest\n' > "$repo/phantom/src/test/BarTest.kt"

cat > "$tmp_dir/config.json" <<'JSON'
{
  "full_paths": [],
  "unknown": "full",
  "full_tasks": [":app:test"]
}
JSON
printf 'full\n' > "$tmp_dir/paths.txt"
printf ':app:test\n' > "$tmp_dir/tasks.txt"

if python3 "$guard" --root "$repo" --toolkit "$root_dir" \
    --config "$tmp_dir/config.json" --tasks-file "$tmp_dir/tasks.txt" \
    --paths-file "$tmp_dir/paths.txt" > "$tmp_dir/without.out" 2> "$tmp_dir/without.err"; then
  fail "expected a coverage failure for the uncovered module without --exclude"
fi
grep -q 'module phantom' "$tmp_dir/without.err" \
  || fail "expected the phantom module in the error, got: $(cat "$tmp_dir/without.err")"

python3 "$guard" --root "$repo" --toolkit "$root_dir" \
    --config "$tmp_dir/config.json" --tasks-file "$tmp_dir/tasks.txt" \
    --paths-file "$tmp_dir/paths.txt" --exclude phantom \
    > "$tmp_dir/with.out" 2> "$tmp_dir/with.err" \
  || fail "expected --exclude phantom to pass, got: $(cat "$tmp_dir/with.err")"

echo "verify_test_task_mapping tests passed"
