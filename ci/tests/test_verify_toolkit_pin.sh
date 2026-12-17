#!/usr/bin/env bash
# ci/verify_toolkit_pin.sh has to see toolkit drift on both hosts. The GitLab
# includes decide what the pinned pipeline runs; on GitHub the `uses:` ref
# decides which workflow body or composite action the runner fetches, the
# toolkit_ref/ref input decides which toolkit checkout the scripts come from,
# and a `--branch <name>` clone follows a moving ref. A consumer that pins one
# side and drifts the other gets two different release chains from one commit,
# which is exactly what happened before the GitHub refs were covered.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"
guard="$root_dir/ci/verify_toolkit_pin.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -f "$guard" ]] || fail "ci/verify_toolkit_pin.sh is missing"

sha_pinned="$(printf 'a%.0s' {1..40})"
sha_other="$(printf 'b%.0s' {1..40})"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# The guard also asks the toolkit project whether the pinned commit is still on
# a ref. These fixtures pin 40-character strings of repeated letters, so the
# probe is pointed at a local file:// tree the harness controls; the guard reads
# the body for any non-HTTP transport, so the same assertion path runs offline.
probe_dir="$tmp_dir/probe"
probe_refs="$probe_dir/repository/commits/$sha_pinned/refs"
mkdir -p "$(dirname "$probe_refs")"
on_main='[{"type":"branch","name":"main"}]'
printf '%s\n' "$on_main" > "$probe_refs"
export MAGISK_CI_TOOLKIT_PROBE_URL="file://$probe_dir"

build_consumer() {
  local dir="$1"
  mkdir -p "$dir/.github/workflows" "$dir/.github/actions/resolve-ci-toolkit" "$dir/scripts"
  cat > "$dir/.gitlab-ci.yml" <<EOF
include:
  - project: magisk3171/shared/magisk-ci-toolkit
    ref: $sha_pinned
    file: /.gitlab/ci/utility.yml
  - project: magisk3171/shared/magisk-ci-toolkit
    ref: $sha_pinned
    file: /.gitlab/ci/android.yml
variables:
  MAGISK_CI_TOOLKIT_REF: "$sha_pinned"
EOF
  cat > "$dir/scripts/resolve_ci_toolkit.sh" <<EOF
TOOLKIT_REF="\${MAGISK_CI_TOOLKIT_REF:-$sha_pinned}"
EOF
  cat > "$dir/.github/actions/resolve-ci-toolkit/action.yml" <<EOF
inputs:
  ref:
    required: false
    default: '$sha_pinned'
EOF
  cat > "$dir/.github/workflows/release.yml" <<EOF
jobs:
  release:
    uses: magisk317/magisk-ci-toolkit/.github/workflows/release-android.yml@$sha_pinned
    with:
      toolkit_ref: $sha_pinned
      package_name: com.example.app
EOF
  # An unrelated `with: ref:` must not be read as a toolkit ref: a checkout of
  # a branch is normal, and a guard that fails on it would never be kept.
  cat > "$dir/.github/workflows/ci.yml" <<EOF
jobs:
  build:
    steps:
      - uses: actions/checkout@v7
        with:
          ref: beta
      - uses: ./.github/actions/resolve-ci-toolkit
        with:
          ref: $sha_pinned
EOF
}

expect_pass() {
  local dir="$1" label="$2" output=''
  if ! output="$(bash "$guard" --root "$dir" 2>&1)"; then
    printf 'FAIL: %s should pass, got:\n%s\n' "$label" "$output" >&2
    exit 1
  fi
  printf '%s\n' "$output" | grep -q 'CI toolkit pin verified' || fail "$label printed no verification line"
}

expect_fail() {
  local dir="$1" label="$2" needle="$3" output='' status=0
  output="$(bash "$guard" --root "$dir" 2>&1)" || status=$?
  if (( status == 0 )); then
    printf 'FAIL: %s should be rejected, but it passed:\n%s\n' "$label" "$output" >&2
    exit 1
  fi
  printf '%s\n' "$output" | grep -qF -- "$needle" || {
    printf 'FAIL: %s failed for the wrong reason, expected %s in:\n%s\n' "$label" "$needle" "$output" >&2
    exit 1
  }
}

clean="$tmp_dir/clean"
build_consumer "$clean"
expect_pass "$clean" "a consumer pinned identically on both hosts"

drift="$tmp_dir/drift-uses"
build_consumer "$drift"
sed -i "s#release-android.yml@$sha_pinned#release-android.yml@$sha_other#" "$drift/.github/workflows/release.yml"
expect_fail "$drift" "a cross-repo uses: at another SHA" "GitHub uses ref differs"

branch="$tmp_dir/branch-uses"
build_consumer "$branch"
sed -i "s#release-android.yml@$sha_pinned#release-android.yml@main#" "$branch/.github/workflows/release.yml"
expect_fail "$branch" "a cross-repo uses: at a branch name" "must be one full toolkit SHA"

drift_input="$tmp_dir/drift-toolkit-ref"
build_consumer "$drift_input"
sed -i "s/^      toolkit_ref: $sha_pinned$/      toolkit_ref: $sha_other/" "$drift_input/.github/workflows/release.yml"
expect_fail "$drift_input" "a toolkit_ref input at another SHA" "GitHub toolkit ref differs"

drift_action="$tmp_dir/drift-action-ref"
build_consumer "$drift_action"
sed -i "s/^          ref: $sha_pinned$/          ref: $sha_other/" "$drift_action/.github/workflows/ci.yml"
expect_fail "$drift_action" "a resolve-ci-toolkit ref input at another SHA" "GitHub toolkit ref differs"

moving="$tmp_dir/clone-branch"
build_consumer "$moving"
cat >> "$moving/.github/workflows/ci.yml" <<EOF
      - name: Resolve CI toolkit
        run: git clone --depth 1 --branch main https://gitlab.com/magisk3171/shared/magisk-ci-toolkit.git .magisk-ci-toolkit
EOF
expect_fail "$moving" "a toolkit clone of a moving branch" "clones the toolkit without a pinned"

pinned_clone="$tmp_dir/clone-pinned"
build_consumer "$pinned_clone"
cat >> "$pinned_clone/.github/workflows/ci.yml" <<EOF
      - name: Resolve CI toolkit
        run: git clone --depth 1 --branch $sha_pinned https://gitlab.com/magisk3171/shared/magisk-ci-toolkit.git .magisk-ci-toolkit
EOF
expect_pass "$pinned_clone" "a toolkit clone pinned to one full SHA"

drift_clone="$tmp_dir/clone-other"
build_consumer "$drift_clone"
cat >> "$drift_clone/.github/workflows/ci.yml" <<EOF
      - name: Resolve CI toolkit
        run: git clone --depth 1 --branch $sha_other https://gitlab.com/magisk3171/shared/magisk-ci-toolkit.git .magisk-ci-toolkit
EOF
expect_fail "$drift_clone" "a toolkit clone at a different SHA" "GitHub toolkit clone ref differs"

# The guard must still catch the GitLab-side drifts it was written for.  One
# drifted include among several is enough to make the pipeline run a different
# toolkit than the pin declares.  This rewrites the first occurrence with bash
# parameter expansion rather than `sed 0,/re/`, because the utility image is
# Alpine and BusyBox sed has no first-match range -- a GNU-only extension fails
# the fixture into staying clean and the guard then correctly passes it.
include_drift="$tmp_dir/include-drift"
build_consumer "$include_drift"
include_yaml="$(cat "$include_drift/.gitlab-ci.yml")"
printf '%s\n' "${include_yaml/    ref: $sha_pinned/    ref: $sha_other}" \
  > "$include_drift/.gitlab-ci.yml"
grep -q "ref: $sha_other" "$include_drift/.gitlab-ci.yml" \
  || fail "the include-drift fixture did not change"
expect_fail "$include_drift" "an include ref at another SHA" "include ref differs"

# A project or group settings variable is expanded in front of the YAML
# `variables:` keyword, so the ref a job actually runs with can differ from the
# ref this repository declares while every static surface still agrees. The
# guard reads the YAML, so without this comparison it prints the declared pin
# and passes on top of an older toolkit checkout — the failure that had three
# repositories resolve their release versionCode with a stale resolver for a
# day while the pin check reported success in every job log.
override="$tmp_dir/runtime-override"
build_consumer "$override"
status=0
output="$(MAGISK_CI_TOOLKIT_REF="$sha_other" bash "$guard" --root "$override" 2>&1)" || status=$?
(( status != 0 )) || fail "a settings-level override of the declared pin was accepted"
printf '%s\n' "$output" | grep -qF 'overrides the ref declared' || {
  printf 'FAIL: override rejected for the wrong reason:\n%s\n' "$output" >&2
  exit 1
}

agree="$tmp_dir/runtime-agrees"
build_consumer "$agree"
if ! output="$(MAGISK_CI_TOOLKIT_REF="$sha_pinned" bash "$guard" --root "$agree" 2>&1)"; then
  printf 'FAIL: a runtime ref equal to the declared pin should pass, got:\n%s\n' "$output" >&2
  exit 1
fi

upper="$tmp_dir/runtime-uppercase"
build_consumer "$upper"
upper_ref="$(printf '%s' "$sha_pinned" | tr '[:lower:]' '[:upper:]')"
if ! output="$(MAGISK_CI_TOOLKIT_REF="$upper_ref" bash "$guard" --root "$upper" 2>&1)"; then
  printf 'FAIL: an uppercase runtime ref naming the same commit should pass, got:\n%s\n' "$output" >&2
  exit 1
fi

# Consistency is not existence. A pin the toolkit project no longer lists on any
# ref stays fetchable by SHA while a merged merge-request ref and
# allowAnySHA1InWant hold it, so every face above agrees and the only symptom is
# a pipeline that stops building. Two of those cost the fleet its CI when the
# toolkit project was deleted and recreated: one pin went straight to 404, the
# other survived as a dangling object with nothing left to protect it.
reachable="$tmp_dir/pin-on-a-ref"
build_consumer "$reachable"
expect_pass "$reachable" "a pin the probe reports on main"

printf '[]\n' > "$probe_refs"
status=0
output="$(bash "$guard" --root "$reachable" 2>&1)" || status=$?
(( status != 0 )) || fail "a toolkit pin on no branch or tag was accepted"
printf '%s\n' "$output" | grep -qF -- 'on no branch or tag' || {
  printf 'FAIL: dangling pin rejected for the wrong reason:\n%s\n' "$output" >&2
  exit 1
}

# The escape hatch has to work, or a probe outage takes every build in the fleet
# down with no way to ship.
status=0
probe_off="$(MAGISK_TOOLKIT_PIN_REACHABILITY=off bash "$guard" --root "$reachable" 2>&1)" || status=$?
(( status == 0 )) || {
  printf 'FAIL: MAGISK_TOOLKIT_PIN_REACHABILITY=off still failed the probe:\n%s\n' "$probe_off" >&2
  exit 1
}
printf '%s\n' "$probe_off" | grep -qF -- 'CI toolkit pin verified' || {
  printf 'FAIL: the disabled probe did not reach the summary line:\n%s\n' "$probe_off" >&2
  exit 1
}

# A probe that cannot be answered (a build box without egress, say) must warn
# and let the consistency verdict stand, never invent a failure.
status=0
probe_out="$(MAGISK_CI_TOOLKIT_PROBE_URL="file://$tmp_dir/no-such-probe-tree" \
  bash "$guard" --root "$reachable" 2>&1)" || status=$?
(( status == 0 )) || {
  printf 'FAIL: an unreachable probe failed the build:\n%s\n' "$probe_out" >&2
  exit 1
}
printf '%s\n' "$probe_out" | grep -qF -- 'skipped the reachability probe' || {
  printf 'FAIL: an unreachable probe did not say it skipped:\n%s\n' "$probe_out" >&2
  exit 1
}
printf '%s\n' "$on_main" > "$probe_refs"

hook_consumer="$tmp_dir/hook-consumer"
build_consumer "$hook_consumer"
git -C "$hook_consumer" init --quiet
hook="$root_dir/ci/git_hooks/verify_consumer_toolkit_pin.sh"
[[ -x "$hook" ]] || fail "consumer toolkit hook is missing or not executable"
if ! output="$(MAGISK_TOOLKIT_PIN_GUARD="$guard" bash "$hook" "$hook_consumer" 2>&1)"; then
  printf 'FAIL: clean consumer was rejected by the hook:\n%s\n' "$output" >&2
  exit 1
fi
sed -i "s/$sha_pinned/$sha_other/g" "$hook_consumer/scripts/resolve_ci_toolkit.sh"
status=0
output="$(MAGISK_TOOLKIT_PIN_GUARD="$guard" bash "$hook" "$hook_consumer" 2>&1)" || status=$?
(( status != 0 )) || fail "the consumer hook accepted resolver fallback drift"
printf '%s\n' "$output" | grep -qF 'resolver fallback differs' || {
  printf 'FAIL: hook rejected resolver drift for the wrong reason:\n%s\n' "$output" >&2
  exit 1
}

printf 'ok: verify_toolkit_pin covers the GitLab includes, every GitHub toolkit ref, settings-level overrides and pin reachability\n'
