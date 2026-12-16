#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$script_dir/../publish_play.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Stub the host toolchain the script bootstraps (apt/gem/ruby/fastlane) and the
# privileged cleanup it performs, so the real script can run unprivileged.
stub_bin="$tmp_dir/bin"
mkdir -p "$stub_bin"
cat > "$stub_bin/apt-get" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$stub_bin/gem" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$stub_bin/ruby" <<'EOF'
#!/usr/bin/env bash
printf '%s' "/nonexistent"
EOF
cat > "$stub_bin/rm" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$stub_bin/python3" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == *"/publish_play.py" ]]; then
  printf '%s\n' "$*" >> "${PUBLISH_PY_STUB_LOG:?PUBLISH_PY_STUB_LOG is required}"
  exit "${PUBLISH_PY_STUB_EXIT:-0}"
fi
exec /usr/bin/python3 "$@"
EOF
chmod +x "$stub_bin"/*

aab_file="$tmp_dir/app.aab"
# Keep the fixture structurally valid so publish_play.py can inspect the base
# manifest before the fastlane stub is reached. The test-only marker is absent
# here; the separate release guard contract covers rejection of test-only AABs.
python3 - "$aab_file" <<'PY'
import sys
import zipfile
with zipfile.ZipFile(sys.argv[1], "w") as bundle:
    bundle.writestr("base/manifest/AndroidManifest.xml", b"<manifest package=\"example.app\" />")
PY

# Best-effort contract: every exit path must leave a machine-readable status in
# the release env file (skipped / published / failed), because the publish job
# runs with allow_failure: true and an orange job still owes an explanation.
run_publish() {
  local env_file="$tmp_dir/status.env"
  rm -f "$env_file" "$tmp_dir/publish-python.log"
  env PATH="$stub_bin:$PATH" \
    PUBLISH_PY_STUB_LOG="$tmp_dir/publish-python.log" \
    PUBLISH_PY_STUB_EXIT="${PUBLISH_PY_STUB_EXIT:-0}" \
    MAGISK_RELEASE_ENV_FILE="$env_file" \
    MAGISK_ANDROID_RELEASE_PACKAGE_NAME="example.app" \
    ANDROID_PUBLISHER_CREDENTIALS='{"type":"service_account"}' \
    MAGISK_PLAY_AAB_FILE="$aab_file" \
    "$@" \
    bash "$script" >"$tmp_dir/run.log" 2>&1
}

alpha_env=(
  MAGISK_PLAY_TRACK=alpha
  MAGISK_PLAY_VERSION_NAME=1.0.0-alpha.1
  MAGISK_PLAY_VERSION_CODE=100
  MAGISK_PLAY_TITLE="Example"
  MAGISK_PLAY_SHORT_DESCRIPTION="Example app"
  MAGISK_PLAY_FULL_DESCRIPTION="Example app description"
  MAGISK_PLAY_CHANGELOG="test changelog"
)

# 1. Review-gate skip: exits 0 and records the skip reason.
rc=0
run_publish "${alpha_env[@]}" \
  MAGISK_PLAY_SKIP_RELEASE=1 MAGISK_PLAY_TRACK_STATUS=IN_REVIEW || rc=$?
[ "$rc" -eq 0 ] || fail "skip path must exit 0 (got $rc)"
grep -Fq 'MAGISK_RELEASE_STATUS=skipped' "$tmp_dir/status.env" ||
  fail "skip path must record status=skipped"
grep -Fq 'MAGISK_RELEASE_SKIP_REASON=IN_REVIEW' "$tmp_dir/status.env" ||
  fail "skip path must record the reason"

# 2. Successful publish: exits 0, records published, calls the native publisher.
rc=0
run_publish "${alpha_env[@]}" || rc=$?
[ "$rc" -eq 0 ] || fail "publish path must exit 0 (got $rc); log: $(cat "$tmp_dir/run.log")"
grep -Fq 'MAGISK_RELEASE_STATUS=published' "$tmp_dir/status.env" ||
  fail "publish path must record status=published"
grep -Fq -- '--track alpha' "$tmp_dir/publish-python.log" ||
  fail "native publisher must receive the resolved track"

# 3. Play-side rejection (native publisher fails): non-zero exit, records failed.
rc=0
PUBLISH_PY_STUB_EXIT=1 run_publish "${alpha_env[@]}" || rc=$?
[ "$rc" -ne 0 ] || fail "publisher failure must exit non-zero"
grep -Fq 'MAGISK_RELEASE_STATUS=failed' "$tmp_dir/status.env" ||
  fail "fastlane failure must record status=failed"
grep -Fq 'MAGISK_RELEASE_FAIL_REASON=' "$tmp_dir/status.env" ||
  fail "fastlane failure must record a reason"

# 4. Pre-flight validation failure also leaves the audit trail.
rc=0
run_publish MAGISK_PLAY_TRACK=bogus MAGISK_PLAY_VERSION_NAME=1.0.0 \
  MAGISK_PLAY_VERSION_CODE=100 || rc=$?
[ "$rc" -ne 0 ] || fail "unsupported track must exit non-zero"
grep -Fq 'MAGISK_RELEASE_STATUS=failed' "$tmp_dir/status.env" ||
  fail "validation failure must record status=failed"

test_only_aab="$tmp_dir/test-only.aab"
python3 - "$test_only_aab" <<'PY'
import sys
import zipfile
with zipfile.ZipFile(sys.argv[1], "w") as bundle:
    bundle.writestr("base/manifest/AndroidManifest.xml", b"<manifest testOnly=\"true\" />")
PY
if python3 "$script_dir/../publish_play.py" --credentials "$tmp_dir/missing.json" --package-name example.app --aab "$test_only_aab" --track alpha --version-code 1 --version-name 1.0.0-alpha.1 >"$tmp_dir/test-only.log" 2>&1; then
  fail "test-only bundle must be rejected before upload"
fi
grep -Fq 'refusing to upload a test-only bundle' "$tmp_dir/test-only.log" || fail "test-only rejection must name the cause"

echo 'PASS: publish_play.sh best-effort status contract'
