#!/usr/bin/env bash
# Offline acceptance test for the preview/stable SDK channel split and the
# single-identity platform rule in .gitlab/ci/android.yml.
#
# What it reproduces, deterministically and in one order: the DEV quality channel
# prepared platforms/android-DEV (as a symlink alias) and the stable 37.2 release
# channel then deleted it -- the stable "drop the preview that could shadow me"
# purge matched ApiLevel 37.2 *through the symlink*, and the platform-presence
# predicate deleted the same way for the same reason. Whichever channel ran second
# destroyed the platform the first one needed, and each channel looked correct in
# isolation, which is why no single-channel test ever caught it.
#
# Rules this file has to keep:
#   * The logic under test is extracted mechanically from android.yml (the region
#     between the two magisk-android-sdk-identity markers) and sourced from there.
#     Re-typing it here would let this test stay green while production stayed
#     broken -- the exact failure mode the bug above came out of.
#   * The test is self-sufficient: the fixture platforms it stages channel roots
#     from are synthesized under the throwaway root, to the exact metadata
#     contract the region under test parses (AndroidVersion.CodeName / ApiLevel
#     from source.properties in magisk_android_platform_metadata, the
#     platforms;android-<id> token in package.xml from
#     magisk_android_rewrite_platform_package_id). Staging them out of a host SDK
#     used to be the default, which made "this runner happens to have
#     android-38.0-beta2 installed" a test precondition: one commit went green
#     and the next went red on nothing but the runner's SDK contents.
#     MAGISK_TEST_SDK_PLATFORMS_DIR remains only as an optional override.
#   * ANDROID_HOME is pinned inside this throwaway tree before anything reads it,
#     every production call that dereferences it re-asserts the pin, and the
#     fixture SDK is snapshotted and re-checked at the end. An earlier revision of
#     this test inherited the build machine's ANDROID_HOME=/opt/android-sdk (the
#     runner's persistent, bind-mounted SDK) and renamed/deleted platforms in it.
#   * No network, no Gradle, no sdkmanager, no CI service. The install step is
#     simulated, and the re-install question is asked out loud so the idempotence
#     assertion can be checked.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
android_yml="$repo_root/.gitlab/ci/android.yml"

# Where the fixture platform trees staged into channel roots come from. The
# default is synthesized under $tmp (see the fixtures section below) so the run
# depends on nothing the runner has installed. MAGISK_TEST_SDK_PLATFORMS_DIR
# remains as an optional override that points the staging source at a real SDK,
# for running the same contract against real package metadata.
fixture_override="${MAGISK_TEST_SDK_PLATFORMS_DIR:-}"

# Identity that carries AndroidVersion.CodeName. The stable copy next to it only
# exists to prove a stable request leaves a preview alone (and vice versa).
fixture_codename="${MAGISK_TEST_PREVIEW_CODENAME:-DEV}"
fixture_stable="android-37.2"
fixture_preview="android-38.0-beta1"
fixture_preview_next="android-38.0-beta2"
# The same preview as a consumer spells it: the catalog's compileSdk value (the
# template strips a leading "android-" itself, so the request never carries it) and
# the package id a job pins (HyperFusion / serialbridge style).
preview_request="${fixture_preview#android-}"

marker_start=">>> magisk-android-sdk-identity:start"
marker_end="<<< magisk-android-sdk-identity:end"

failures=0
checks=0
channel_result=""
tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT
trap 'cleanup; trap - HUP; kill -HUP $$' HUP
trap 'cleanup; trap - INT;  kill -INT $$' INT
trap 'cleanup; trap - TERM; kill -TERM $$' TERM

# Pin ANDROID_HOME to the throwaway tree before anything can inherit one. On the
# build machine the login shell exports ANDROID_HOME=/opt/android-sdk -- the same
# path the runners' pre_build_script injects into real jobs -- so an unpinned call
# here would run production renames and deletions against a live SDK.
ANDROID_HOME="$tmp/scratch-guard"
ANDROID_SDK_ROOT="$ANDROID_HOME"
export ANDROID_HOME ANDROID_SDK_ROOT
mkdir -p "$ANDROID_HOME"

die() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
ok() {
  checks=$((checks + 1))
  printf '  ok    %s\n' "$*"
}
bad() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  printf '  FAIL  %s\n' "$*" >&2
}

check() {
  # check <expected-success:0|1> <description> <command...>
  local expect="$1" subject="$2"
  shift 2
  local status=0
  "$@" >/dev/null 2>&1 || status=$?
  if [ "$expect" = 0 ] && [ "$status" -eq 0 ]; then
    ok "$subject"
  elif [ "$expect" = 1 ] && [ "$status" -ne 0 ]; then
    ok "$subject (declined, status $status)"
  elif [ "$expect" = 0 ]; then
    bad "$subject -- expected success, got status $status: $*"
  else
    bad "$subject -- expected refusal, but it succeeded: $*"
  fi
}

dump_layout() {
  local root="$1"
  printf '  actual layout of %s/platforms:\n' "$root" >&2
  ls -lA "$root/platforms" >&2 2>/dev/null || printf '    <no platforms directory>\n' >&2
}

layout_snapshot() {
  find "$1" -mindepth 1 -maxdepth 1 -printf '%P\n' | sort | tr '\n' ' '
}

list_platforms() {
  # Display helper for "what is in this root right now", find-based so odd names print
  # the same way they are asserted.
  find "$1/platforms" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | tr '\n' ' '
}

# ---------------------------------------------------------------------------
# Extract the production logic under test.
# ---------------------------------------------------------------------------
step "extracting the platform identity contract from $(basename "$android_yml")"

[ -e "$android_yml" ] || die "missing $android_yml"
grep -qF "$marker_start" "$android_yml" || die "marker '$marker_start' not found in $android_yml"
grep -qF "$marker_end" "$android_yml" || die "marker '$marker_end' not found in $android_yml"

identity_sh="$tmp/identity.sh"
awk -v start="$marker_start" -v stop="$marker_end" '
  index($0, start) { capture = 1; next }
  index($0, stop) { capture = 0; next }
  capture { sub(/^[ \t]+/, ""); print }
' "$android_yml" > "$identity_sh"

[ -s "$identity_sh" ] || die "extracted nothing between the identity markers"

# The markers must still bracket a real contract: if any of these helpers moved out
# of the region, this test stopped covering the code it was written for.
required_functions='magisk_android_is_preview_request
magisk_android_is_codename_request
magisk_android_platform_metadata
magisk_android_platform_matches_request
magisk_android_platform_is_expected
magisk_android_platform_request_satisfied
magisk_android_remove_platform
magisk_android_rewrite_platform_package_id
magisk_android_purge_shadowing_platforms
magisk_android_purge_superseded_previews
magisk_android_print_platform_layout
magisk_android_converge_platform_identity
magisk_android_channel_name
magisk_android_sdk_root_for'
missing_functions=0
while IFS= read -r function_name; do
  [ -n "$function_name" ] || continue
  if grep -q "^[[:space:]]*${function_name}()[[:space:]]*{" "$identity_sh"; then
    ok "extracted $function_name"
  else
    bad "$function_name is not defined inside the marked region"
    missing_functions=$((missing_functions + 1))
  fi
done <<EOF
$required_functions
EOF
[ "$missing_functions" -eq 0 ] || die "the identity contract moved out of the marked region; nothing left to test"

bash -n "$identity_sh" || die "extracted logic is not valid bash"
ok "extracted region parses as bash ($(wc -l < "$identity_sh" | tr -d ' ') lines)"

# shellcheck source=/dev/null disable=SC1090,SC1091
. "$identity_sh"

# ---------------------------------------------------------------------------
# Fixtures: minimal platform trees synthesized under the throwaway root, then
# staged from there into channel roots. An override may still stage from a real
# SDK, but nothing on the default path may depend on what the host installed.
# ---------------------------------------------------------------------------
if [ -n "$fixture_override" ]; then
  fixture_platforms="$fixture_override"
  [ -d "$fixture_platforms" ] \
    || die "MAGISK_TEST_SDK_PLATFORMS_DIR=$fixture_platforms is not a directory (unset it to run against the synthesized fixtures)"
else
  fixture_platforms="$tmp/fixtures/platforms"
fi

make_fixture_platform() {
  # make_fixture_platform <dir> <codename> <api level> <beta version>
  # A minimal-but-honest platform directory, built to the exact contract the
  # region under test parses -- verified by reading android.yml, not by copying
  # a host package.xml:
  #   * magisk_android_platform_metadata reads only AndroidVersion.CodeName and
  #     AndroidVersion.ApiLevel from source.properties (plus the basename).
  #   * magisk_android_rewrite_platform_package_id is the only production reader
  #     of package.xml and touches only the platforms;android-<id> token; the
  #     api-level/codename/beta children below mirror what sdkmanager would have
  #     written and are parsed by nothing here.
  #   * android.jar is what the gradle-side path lookup opens; this test asserts
  #     its presence, the production logic never reads its contents.
  local dir="$1" codename="$2" api_level="$3" beta="$4"
  mkdir -p "$dir"
  {
    printf 'Pkg.Desc=Android SDK Platform %s\n' "${codename:-$api_level}"
    printf 'Pkg.UserSrc=false\n'
    printf 'Pkg.Revision=1\n'
    printf 'AndroidVersion.ApiLevel=%s\n' "$api_level"
    printf 'AndroidVersion.CodeName=%s\n' "$codename"
    [ -n "$beta" ] && printf 'AndroidVersion.BetaVersion=%s\n' "$beta"
    printf 'AndroidVersion.ExtensionLevel=25\n'
    printf 'AndroidVersion.IsBaseFramework=true\n'
  } > "$dir/source.properties"
  {
    printf '<localPackage path="platforms;%s" obsolete="false">\n' "$(basename "$dir")"
    printf '  <api-level>%s</api-level>\n' "$api_level"
    [ -n "$codename" ] && printf '  <codename>%s</codename>\n' "$codename"
    [ -n "$beta" ] && printf '  <beta>%s</beta>\n' "$beta"
    printf '  <display-name>Android SDK Platform %s</display-name>\n' "$(basename "$dir")"
    printf '</localPackage>\n'
  } > "$dir/package.xml"
  : > "$dir/android.jar"
}

if [ -z "$fixture_override" ]; then
  mkdir -p "$fixture_platforms"
  make_fixture_platform "$fixture_platforms/$fixture_stable" "" "37.2" ""
  make_fixture_platform "$fixture_platforms/$fixture_preview" "$fixture_codename" "37.2" "1"
  make_fixture_platform "$fixture_platforms/$fixture_preview_next" "$fixture_codename" "37.2" "2"
fi

step "staging fixtures from $fixture_platforms$(
  [ -n "$fixture_override" ] && printf ' (MAGISK_TEST_SDK_PLATFORMS_DIR override)' || printf ' (synthesized)'
)"

for fixture_dir in "$fixture_stable" "$fixture_preview" "$fixture_preview_next"; do
  props="$fixture_platforms/$fixture_dir/source.properties"
  if [ -z "$fixture_override" ]; then
    # Synthesized a few lines above; a miss here is this builder failing, not a
    # package the runner is missing.
    [ -f "$props" ] || die "could not synthesize fixture platform $fixture_dir under $fixture_platforms"
  else
    [ -f "$props" ] || die "the SDK at MAGISK_TEST_SDK_PLATFORMS_DIR=$fixture_platforms has no platform $fixture_dir (unset it to use the synthesized fixtures)"
  fi
  printf '  fixture %-20s codename=%-4s api=%s beta=%s\n' "$fixture_dir" \
    "$(sed -n 's/^AndroidVersion\.CodeName=//p' "$props" | head -n 1)" \
    "$(sed -n 's/^AndroidVersion\.ApiLevel=//p' "$props" | head -n 1)" \
    "$(sed -n 's/^AndroidVersion\.BetaVersion=//p' "$props" | head -n 1)"
done
grep -q "^AndroidVersion\.CodeName=${fixture_codename}\$" "$fixture_platforms/$fixture_preview/source.properties" \
  || die "fixture $fixture_preview does not carry AndroidVersion.CodeName=$fixture_codename"
grep -q "^AndroidVersion\.CodeName=${fixture_codename}\$" "$fixture_platforms/$fixture_preview_next/source.properties" \
  || die "fixture $fixture_preview_next does not carry AndroidVersion.CodeName=$fixture_codename"

# Witness against ever touching the real SDK again: its contents are recorded here
# and re-checked after every destructive call below.
fixture_witness_before="$(layout_snapshot "$fixture_platforms")"

# Stands in for the runner's persistent, bind-mounted SDK root (on these runners
# /opt/android-sdk), i.e. the ANDROID_HOME that is already in effect when the
# template's before_script starts. Channel roots must hang off THIS path.
sdk_base="$tmp/sdk"
mkdir -p "$sdk_base/platforms"
# The legacy shared root, with all three platforms piled into one platforms/
# directory -- the layout every runner has today. Nothing below may touch it.
make_stub() {
  # make_stub <root> <directory name> <codename> <api level> -- a two-file stand-in
  # for a platform (source.properties + package.xml is all the predicates read),
  # used for shapes a real SDK does not hand you and for witness directories.
  local root="$1" name="$2" codename="$3" api_level="$4"
  local dir="$root/platforms/$name"
  mkdir -p "$dir"
  {
    printf 'Pkg.Desc=Android SDK Platform %s\n' "${codename:-$api_level}"
    printf 'Pkg.Revision=1\n'
    printf 'AndroidVersion.ApiLevel=%s\n' "$api_level"
    printf 'AndroidVersion.CodeName=%s\n' "$codename"
    printf 'AndroidVersion.ExtensionLevel=25\n'
  } > "$dir/source.properties"
  printf '<localPackage path="platforms;%s" obsolete="false"></localPackage>\n' "$name" > "$dir/package.xml"
}
for legacy_dir in "$fixture_stable" "$fixture_preview" "$fixture_preview_next"; do
  case "$legacy_dir" in
    "$fixture_stable") make_stub "$sdk_base" "$legacy_dir" "" "37.2" ;;
    *) make_stub "$sdk_base" "$legacy_dir" "$fixture_codename" "37.2" ;;
  esac
done
legacy_witness_before="$(layout_snapshot "$sdk_base/platforms")"

platform_package_for() {
  # The platform package a request spells when it names its own package id
  # (HyperFusion / serialbridge pin exactly this at job level).
  local request="$1"
  printf 'platforms;android-%s\n' "$request"
}

preview_package_for() {
  # The package id the DEV channel's job-level MAGISK_ANDROID_COMPILE_SDK_PACKAGE
  # pins today. Deliberately the *older* beta while the toolkit default names a
  # newer one: any leftover beta-version literal in the template then fails here.
  local request="$1"
  if magisk_android_is_codename_request "$request"; then
    printf 'platforms;%s\n' "$fixture_preview"
  else
    platform_package_for "$request"
  fi
}

copy_fixture_platform() {
  # $1 = root, $2 = fixture directory name (android-<version>).
  cp -a "$fixture_platforms/$2" "$1/platforms/"
}

new_root() {
  # new_root <request> <package> -- the SDK root production picks for this
  # (compileSdk, package) pair, seeded as if that job's install step had already
  # delivered the platform its package pin names.
  local request="$1" package="$2"
  local root
  root="$(magisk_android_sdk_root_for "$request" "$package" "$sdk_base")"
  mkdir -p "$root/platforms"
  case "$package" in
    "platforms;$fixture_preview") copy_fixture_platform "$root" "$fixture_preview" ;;
    "platforms;$fixture_preview_next") copy_fixture_platform "$root" "$fixture_preview_next" ;;
    "platforms;$fixture_stable"|"platforms;android-$fixture_stable") copy_fixture_platform "$root" "$fixture_stable" ;;
  esac
  printf '%s\n' "$root"
}

with_root() {
  # with_root <root> <production function> [args...] -- call a production predicate
  # with ANDROID_HOME pinned to <root> *inside* the child shell. Assigning in the
  # child's own body rather than through env matters: a startup file can re-export
  # ANDROID_HOME over an env-supplied value, which is how an earlier revision of
  # this test ended up running converge against /opt/android-sdk. The child refuses
  # to run at all unless the effective root is the requested one and sits under the
  # throwaway tree.
  local root="$1"
  shift
  bash -c '
    set -euo pipefail
    ANDROID_HOME="$1"
    ANDROID_SDK_ROOT="$1"
    export ANDROID_HOME ANDROID_SDK_ROOT
    if [ "$ANDROID_HOME" != "$2" ]; then
      printf "FATAL: ANDROID_HOME drift: %s (expected %s)\n" "$ANDROID_HOME" "$2" >&2
      exit 70
    fi
    case "$ANDROID_HOME" in
      "$3"/*) : ;;
      *)
        printf "FATAL: refusing to run against %s: outside the throwaway root %s\n" "$ANDROID_HOME" "$3" >&2
        exit 71
        ;;
    esac
    source "$4"
    shift 4
    "$@"
  ' _ "$root" "$root" "$tmp" "$identity_sh" "$@"
}

check_installed() {
  # Mirror of the platform branch of sdk_package_installed in the android anchor.
  with_root "$1" magisk_android_platform_request_satisfied "$2" "$3"
}

run_channel() {
  # One job on one channel: the two production converge passes with the install
  # decision and the platform-presence predicate between them, in the order
  # before_script runs them. Diagnostics go to stderr; the only stdout line is
  # "<reinstall-needed:yes|no> <platform package>".
  local root="$1" request="$2" package="$3"
  (
    set -euo pipefail
    ANDROID_HOME="$root"
    ANDROID_SDK_ROOT="$root"
    export ANDROID_HOME ANDROID_SDK_ROOT
    case "$ANDROID_HOME" in
      "$tmp"/*) : ;;
      *) printf 'FATAL: refusing to run a channel against %s\n' "$ANDROID_HOME" >&2; exit 71 ;;
    esac
    magisk_android_converge_platform_identity "$request" optional 1>&2
    local reinstall=no
    if ! magisk_android_platform_request_satisfied "$request" "$package"; then
      reinstall=yes
      # Stand-in for `android sdk install` / sdkmanager, which this test never runs.
      if magisk_android_is_preview_request "$request"; then
        make_stub "$root" "android-${package#platforms;}" "$fixture_codename" "37.2"
      else
        make_stub "$root" "android-${package#platforms;}" "" "37.2"
      fi
    fi
    magisk_android_converge_platform_identity "$request" required 1>&2
    printf '%s %s\n' "$reinstall" "$package"
  )
}

run_channel_or_fail() {
  # Runs run_channel, records its answer in channel_result, and reports an abort as
  # a failed assertion instead of dying silently.
  local subject="$1" root="$2" request="$3" package="$4"
  local out status=0
  out="$(run_channel "$root" "$request" "$package")" || status=$?
  if [ "$status" -ne 0 ]; then
    channel_result=""
    bad "$subject aborted with status $status (request '$request', package '$package')"
    dump_layout "$root"
    return
  fi
  channel_result="$out"
  printf '  install decision: %s\n' "$out"
}

assert_no_reinstall() {
  local subject="$1" line="$channel_result"
  case "$line" in
    "no "*)
    ok "$subject"
      ;;
    *)
    bad "$subject -- install decision was: ${line:-<none>}"
      ;;
  esac
}

assert_no_symlinks_in_root() {
  # The alias scheme this change replaces left platforms/android-DEV as a symlink, and
  # sdklib then reported the same package id twice: "Observed package id ... in
  # inconsistent location ..." followed by "Already observed package id ... Skipping
  # duplicate at ...". A link anywhere inside a channel root reintroduces that class of
  # wrong-package resolution, so none is tolerated.
  # Scoped to the places a package identity can live (the root itself and its platform
  # entries), so a symlink shipped *inside* a Google payload cannot make this flaky.
  local subject="$1" root="$2" links
  links="$(
    {
      find "$root" -mindepth 1 -maxdepth 1 -type l -printf '%p -> %l\n' 2>/dev/null
      find "$root/platforms" -mindepth 1 -maxdepth 1 -type l -printf '%p -> %l\n' 2>/dev/null
    } | tr '\n' ' '
  )"
  if [ -z "$links" ]; then
    ok "$subject"
  else
    bad "$subject -- symlinks present: $links"
  fi
}

assert_package_ids_match_directory_names() {
  # Mechanically the two sdklib warnings above: a platform whose package.xml declares a
  # different id than its own directory name is, by construction, an "inconsistent
  # location" (and a second directory declaring the same id is the "Skipping duplicate").
  local subject="$1" root="$2" dir declared offenders=""
  [ -d "$root/platforms" ] || { bad "$subject -- no platforms directory"; return; }
  for dir in "$root"/platforms/*/; do
    [ -d "$dir" ] || continue
    dir="${dir%/}"
    declared="$(sed -n 's/.*<localPackage path="\([^"]*\)".*/\1/p' "$dir/package.xml" 2>/dev/null | head -n 1)"
    if [ "$declared" != "platforms;$(basename "$dir")" ]; then
      offenders="$offenders $(basename "$dir")=$declared"
    fi
  done
  if [ -z "$offenders" ]; then
    ok "$subject (every platform declares the id of its own directory name)"
  else
    bad "$subject -- id/name mismatch:$offenders"
  fi
}

assert_agp_platform_path_lookup() {
  # The minimal reproduction judgement for the 51-second failure (XposedSmsCode beta
  # tip fc2fc120b, pipeline 3215466411, job 19098407285):
  #   Linked preview platform android-DEV -> android-38.0-beta1
  #   Observed package id 'platforms;android-38.0-beta1' in inconsistent location
  #     '/opt/android-sdk/platforms/android-DEV' (Expected '.../android-38.0-beta1')
  #   Already observed package id 'platforms;android-38.0-beta1' in
  #     '.../android-38.0-beta1'. Skipping duplicate at '.../platforms/android-DEV'
  #   > Failed to find Platform SDK with path: platforms;android-DEV
  # That job had installed the platform itself seconds earlier and nobody deleted it:
  # the symlink alias is what made AGP's *path* lookup unanswerable, because sdklib
  # skips the alias as a duplicate of the directory it points at. So a passing channel
  # root here must satisfy exactly what that lookup needs: the requested name is a real
  # directory (never a link), it carries the requested codename, the root holds no
  # platform symlink, and no superseded beta name is left to be observed twice.
  # $3 = expected platform identity (android-<compileSdk>), $4 = expected
  # AndroidVersion.CodeName (empty for a stable request), $5 = 1 to also require that
  # no android-3*-beta* name survives in this root.
  local subject="$1" root="$2" identity="$3" want_codename="$4" forbid_betas="$5"
  local dir="$root/platforms/$identity" problems=""
  local links betas codename
  if [ ! -d "$dir" ]; then
    problems="$problems missing-directory($identity)"
  elif [ -L "$dir" ]; then
    problems="$problems symlink-not-directory($identity)"
  fi
  if [ -d "$dir" ]; then
    codename="$(sed -n 's/^AndroidVersion\.CodeName=//p' "$dir/source.properties" 2>/dev/null | head -n 1)"
    if [ "$codename" != "$want_codename" ]; then
      problems="$problems codename='$codename'!='$want_codename'"
    fi
  fi
  links="$(find "$root/platforms" -mindepth 1 -maxdepth 1 -type l -printf '%f ' 2>/dev/null)"
  [ -z "$links" ] || problems="$problems symlinks($links)"
  if [ "$forbid_betas" = 1 ]; then
    betas="$(find "$root/platforms" -mindepth 1 -maxdepth 1 -name 'android-3*-beta*' -printf '%f ' 2>/dev/null)"
    [ -z "$betas" ] || problems="$problems superseded-betas($betas)"
  fi
  if [ -z "$problems" ]; then
    ok "$subject -- platforms/$identity resolves by path, CodeName='${want_codename:-<none>}'"
  else
    bad "$subject -- $problems"
  fi
}

assert_root_is_channel_of() {
  # Isolation has to be *under* the root that is in effect (the bind-mounted persistent
  # SDK on these runners), otherwise it silently points at a throwaway container path
  # and every job re-downloads its SDK.
  local subject="$1" root="$2" base="$3"
  case "$root" in
    "$base"/channels/*/*) bad "$subject -- channel name contains a path separator: $root" ;;
    "$base"/channels/*) ok "$subject -- $root" ;;
    *) bad "$subject -- $root is not a channel root under $base" ;;
  esac
}

# ---------------------------------------------------------------------------
# Case 0: both request shapes, and the SDK roots they get.
# ---------------------------------------------------------------------------
step "case 0: both preview request shapes, and per-channel SDK roots"

check 0 "DEV is recognised as a preview request" magisk_android_is_preview_request "DEV"
check 0 "$preview_request is recognised as a preview request" magisk_android_is_preview_request "$preview_request"
check 1 "37.2 is NOT a preview request" magisk_android_is_preview_request "37.2"
check 1 "37 is NOT a preview request" magisk_android_is_preview_request "37"
check 0 "DEV is a bare-codename request (needs a preview package default)" magisk_android_is_codename_request "DEV"
check 1 "$preview_request is not a bare-codename request (it already names its package)" magisk_android_is_codename_request "$preview_request"

root_dev="$(magisk_android_sdk_root_for "DEV" "$(preview_package_for "DEV")" "$sdk_base")"
root_beta2="$(magisk_android_sdk_root_for "DEV" "platforms;$fixture_preview_next" "$sdk_base")"
root_version="$(magisk_android_sdk_root_for "$preview_request" "$(platform_package_for "$preview_request")" "$sdk_base")"
root_stable="$(magisk_android_sdk_root_for "37.2" "$(platform_package_for "37.2")" "$sdk_base")"
check 1 "the DEV channel root is not the stable channel root" test "$root_dev" = "$root_stable"
check 1 "the version-shaped preview root is not the stable channel root" test "$root_version" = "$root_stable"
check 1 "the two beta pins of the same codename get separate roots (no rename ping-pong)" test "$root_dev" = "$root_beta2"
check 1 "a stable request no longer shares the base root with the legacy layout" test "$root_stable" = "$sdk_base"
assert_root_is_channel_of "the DEV channel lives under the effective SDK root" "$root_dev" "$sdk_base"
assert_root_is_channel_of "the second beta pin lives under the effective SDK root" "$root_beta2" "$sdk_base"
assert_root_is_channel_of "the version-shaped channel lives under the effective SDK root" "$root_version" "$sdk_base"
assert_root_is_channel_of "the stable channel lives under the effective SDK root" "$root_stable" "$sdk_base"
check 0 "a request with no compileSdk falls back to the base root" \
  test "$(magisk_android_sdk_root_for "" "" "$sdk_base")" = "$sdk_base"
hostile_root="$(magisk_android_sdk_root_for '../../etc' '' "$sdk_base")"
case "$hostile_root" in
  "$sdk_base"/channels/*/*)
    bad "a hostile compileSdk escaped channels/ with an extra path segment: $hostile_root"
    ;;
  "$sdk_base"/channels/*)
    ok "a hostile compileSdk stays one segment inside channels/ (${hostile_root##*/})"
    ;;
  *)
    bad "a hostile compileSdk fell off the channels/ path: $hostile_root"
    ;;
esac
printf '  roots under the effective base %s:\n' "$sdk_base"
printf '    DEV + %s        -> %s\n' "$(preview_package_for "DEV")" "$root_dev"
printf '    DEV + platforms;%s -> %s\n' "$fixture_preview_next" "$root_beta2"
printf '    %s + %s -> %s\n' "$preview_request" "$(platform_package_for "$preview_request")" "$root_version"
printf '    37.2 + %s      -> %s\n' "$(platform_package_for "37.2")" "$root_stable"

# ---------------------------------------------------------------------------
# Case 1: the shipped regression order -- DEV(beta1), then 37.2, then DEV again.
# ---------------------------------------------------------------------------
step "case 1: DEV channel (request DEV, job-pinned package $(preview_package_for "DEV"))"

root1="$(new_root "DEV" "$(preview_package_for "DEV")")"
printf '  seeded with: %s\n' "$(list_platforms "$root1")"
run_channel_or_fail "DEV channel job" "$root1" "DEV" "$(preview_package_for "DEV")"
assert_no_reinstall "DEV channel adopted the beta already on disk instead of installing a second name"

dev_dir="$root1/platforms/android-DEV"
check 0 "platforms/android-DEV exists" test -d "$dev_dir"
check 1 "android-DEV is a real directory, not an alias" test -L "$dev_dir"
dev_codename="$(sed -n 's/^AndroidVersion\.CodeName=//p' "$dev_dir/source.properties" | head -n 1)"
if [ "$dev_codename" = "$fixture_codename" ]; then
  ok "android-DEV reports AndroidVersion.CodeName=$dev_codename"
else
  bad "android-DEV reports AndroidVersion.CodeName='$dev_codename', expected '$fixture_codename'"
fi
dev_package_id="$(sed -n 's/.*<localPackage path="\([^"]*\)".*/\1/p' "$dev_dir/package.xml" | head -n 1)"
if [ "$dev_package_id" = "platforms;android-DEV" ]; then
  ok "android-DEV declares package id platforms;android-DEV (the name sdklib/AGP looks up)"
else
  bad "android-DEV declares package id '$dev_package_id', expected 'platforms;android-DEV'"
fi
leftover_beta="$(find "$root1/platforms" -mindepth 1 -maxdepth 1 -name 'android-3*-beta*' -print | tr '\n' ' ')"
if [ -z "$leftover_beta" ]; then
  ok "no android-3*-beta* directory or symlink is left in the preview root"
else
  bad "superseded preview names survived: $leftover_beta"
fi
check 0 "the gradle-side request path exists (platforms/android-DEV/android.jar)" test -f "$dev_dir/android.jar"
assert_no_symlinks_in_root "the DEV channel root contains no symlink at all" "$root1"
assert_package_ids_match_directory_names "the DEV channel root cannot trigger a duplicate-package warning" "$root1"
assert_agp_platform_path_lookup "AGP resolves the DEV request by path (the 51s failure's missing lookup)" \
  "$root1" "android-DEV" "$fixture_codename" 1

# ---------------------------------------------------------------------------
# Case 1b: same codename, newer beta pin -- version-agnosticism.
# ---------------------------------------------------------------------------
step "case 1b: DEV channel pinned to the newer preview $fixture_preview_next"

root1b="$(new_root "DEV" "platforms;$fixture_preview_next")"
printf '  seeded with: %s\n' "$(list_platforms "$root1b")"
run_channel_or_fail "DEV channel job on $fixture_preview_next" "$root1b" "DEV" "platforms;$fixture_preview_next"
assert_no_reinstall "the newer beta was adopted by the same codename rule (no beta-specific code path)"
check 0 "the newer beta also ends up as platforms/android-DEV" test -d "$root1b/platforms/android-DEV"
check 0 "its metadata still says CodeName=$fixture_codename" \
  grep -q "^AndroidVersion\.CodeName=${fixture_codename}\$" "$root1b/platforms/android-DEV/source.properties"
leftover_beta1b="$(find "$root1b/platforms" -mindepth 1 -maxdepth 1 -name 'android-3*-beta*' -print | tr '\n' ' ')"
if [ -z "$leftover_beta1b" ]; then
  ok "no superseded preview name left in the $fixture_preview_next root either"
else
  bad "superseded preview names survived in the $fixture_preview_next root: $leftover_beta1b"
fi
check 1 "the two beta roots did not interfere: the $fixture_preview root still has its own platform" \
  test -e "$root1/platforms/$fixture_preview"
assert_no_symlinks_in_root "the $fixture_preview_next channel root contains no symlink" "$root1b"
assert_agp_platform_path_lookup "AGP resolves the $fixture_preview_next pin by path" \
  "$root1b" "android-DEV" "$fixture_codename" 1

# ---------------------------------------------------------------------------
# Case 2: the stable channel runs next -- it must not reach into a preview root.
# ---------------------------------------------------------------------------
step "case 2: stable 37.2 channel, after the DEV channels prepared their platforms"

dev_snapshot_before="$(layout_snapshot "$root1/platforms")"
root2="$(new_root "37.2" "$(platform_package_for "37.2")")"
# Plant the debris the old implementation left in a shared root: a preview that
# shares this request's ApiLevel, a preview whose ApiLevel does NOT match, and an
# android-DEV alias pointing at a preview. The stable pass must drop every
# codename-bearing platform (any of them could answer a 37.2 request -- ApiLevel is
# not a discriminator) and unlink the alias without following it.
make_stub "$root2" "$fixture_preview" "$fixture_codename" "37.2"
make_stub "$root2" "android-99.9-beta9" "$fixture_codename" "99.9"
ln -s "$fixture_preview" "$root2/platforms/android-DEV"
printf '  seeded with: %s\n' "$(list_platforms "$root2")"
run_channel_or_fail "stable 37.2 channel job" "$root2" "37.2" "$(platform_package_for "37.2")"
assert_no_reinstall "the stable channel did not re-install its platform either"

check 0 "stable platform $fixture_stable is intact" test -d "$root2/platforms/$fixture_stable"
check 0 "$fixture_stable still has its android.jar" test -f "$root2/platforms/$fixture_stable/android.jar"
check 1 "the shadowing preview inside the stable root was removed" test -e "$root2/platforms/$fixture_preview"
check 1 "a preview with a non-matching ApiLevel was removed too (the decision is codename-based, not api-level)" \
  test -e "$root2/platforms/android-99.9-beta9"
check 1 "the legacy android-DEV alias in the stable root is gone (unlinked, not followed)" \
  test -e "$root2/platforms/android-DEV"

dev_snapshot_after="$(layout_snapshot "$root1/platforms")"
if [ "$dev_snapshot_before" = "$dev_snapshot_after" ]; then
  ok "the stable run left the preview channel root untouched: $dev_snapshot_after"
else
  bad "the stable run changed the preview channel root: before [$dev_snapshot_before] after [$dev_snapshot_after]"
  dump_layout "$root1"
fi
check 0 "the preview channel still has its platform after the stable run" test -d "$root1/platforms/android-DEV"
check 0 "the second beta pin's channel root survived the stable run" test -d "$root1b/platforms/android-DEV"
assert_agp_platform_path_lookup "AGP resolves the stable request by path" \
  "$root2" "$fixture_stable" "" 1

# Isolation evidence, printed rather than only asserted: after DEV -> beta2-DEV ->
# 37.2 on one base root, each channel's platforms/ still holds exactly its own
# identity and nothing else.
printf '  isolation evidence (three channel roots under one base root, after all three ran):\n'
printf '    %-46s %s\n' "${root1##*/}/platforms" "$(list_platforms "$root1")"
printf '    %-46s %s\n' "${root1b##*/}/platforms" "$(list_platforms "$root1b")"
printf '    %-46s %s\n' "${root2##*/}/platforms" "$(list_platforms "$root2")"
printf '    %-46s %s\n' "legacy base platforms/ (untouched)" "$(layout_snapshot "$sdk_base/platforms")"

# ---------------------------------------------------------------------------
# Case 3: the DEV channel runs again -- idempotent, nothing to re-download.
# ---------------------------------------------------------------------------
step "case 3: DEV channel again (idempotence)"

snapshot_before="$(layout_snapshot "$root1/platforms")"
run_channel_or_fail "DEV channel repeat job" "$root1" "DEV" "$(preview_package_for "DEV")"
assert_no_reinstall "the repeat pass asked for no re-install (presence is identity-based, so the renamed platform counts)"
snapshot_after="$(layout_snapshot "$root1/platforms")"
if [ "$snapshot_before" = "$snapshot_after" ]; then
  ok "platform layout unchanged: $snapshot_after"
else
  bad "platform layout changed on a repeat run: before [$snapshot_before] after [$snapshot_after]"
  dump_layout "$root1"
fi
check 0 "gradle-side request path still present" test -f "$root1/platforms/android-DEV/android.jar"
check 0 "presence predicate reports installed for DEV" \
  check_installed "$root1" "DEV" "$(preview_package_for "DEV")"

# ---------------------------------------------------------------------------
# Case 4: the version-shaped preview request (HyperFusion / serialbridge spelling).
# ---------------------------------------------------------------------------
step "case 4: version-shaped preview request $preview_request in its own root"

root4="$(magisk_android_sdk_root_for "$preview_request" "$(platform_package_for "$preview_request")" "$sdk_base")"
mkdir -p "$root4/platforms"
make_stub "$root4" "$fixture_preview" "$fixture_codename" "37.2"
# A stable platform sharing the preview's ApiLevel sits in this root. A preview
# request must not run the stable shadow purge, so it survives.
make_stub "$root4" "$fixture_stable" "" "37.2"
printf '  seeded with: %s\n' "$(list_platforms "$root4")"
run_channel_or_fail "$preview_request channel job" "$root4" "$preview_request" "$(platform_package_for "$preview_request")"
assert_no_reinstall "the version-shaped request needed no install (its directory already had its own name)"

check 0 "platforms/$fixture_preview kept its own name (nothing to rename)" test -d "$root4/platforms/$fixture_preview"
check 0 "the stable platform in the same root was not purged (a preview request skips the stable purge)" \
  test -d "$root4/platforms/$fixture_stable"
check 1 "no second name for the same preview appeared" test -e "$root4/platforms/android-DEV"
check 0 "presence predicate reports installed for $preview_request" \
  check_installed "$root4" "$preview_request" "$(platform_package_for "$preview_request")"
assert_no_symlinks_in_root "the version-shaped channel root contains no symlink" "$root4"
assert_agp_platform_path_lookup "AGP resolves $preview_request by path (identity keeps its own name, so no beta-name ban here)" \
  "$root4" "$fixture_preview" "$fixture_codename" 0

# ---------------------------------------------------------------------------
# Case 5: legacy alias repair (the state every warm runner root was in today).
# ---------------------------------------------------------------------------
step "case 5: legacy android-DEV symlink alias is repaired into a real platform"

# A root still in the pre-change state (real beta directory + android-DEV symlink
# alias), which is what every warm runner root looked like before this fix. The path
# is arbitrary here: converge only reads what is inside the root it is handed.
root5="$tmp/legacy-base/channels/DEV-android-38-0-beta1"
mkdir -p "$root5/platforms"
make_stub "$root5" "$fixture_preview" "$fixture_codename" "37.2"
ln -s "$fixture_preview" "$root5/platforms/android-DEV"
printf '  seeded with: %s\n' "$(list_platforms "$root5")"
run_channel_or_fail "DEV channel job on a legacy alias root" "$root5" "DEV" "$(preview_package_for "DEV")"

check 0 "android-DEV became a real directory" test -d "$root5/platforms/android-DEV"
check 1 "android-DEV is no longer a symlink" test -L "$root5/platforms/android-DEV"
check 1 "the old alias target was not left behind as a second name" test -e "$root5/platforms/$fixture_preview"
check 0 "the platform metadata followed the rename (CodeName still $fixture_codename)" \
  grep -q "^AndroidVersion\.CodeName=${fixture_codename}\$" "$root5/platforms/android-DEV/source.properties"
check 0 "the package id followed the rename" \
  grep -q '<localPackage path="platforms;android-DEV"' "$root5/platforms/android-DEV/package.xml"
assert_no_symlinks_in_root "the repaired root contains no symlink" "$root5"
assert_package_ids_match_directory_names "the repaired root cannot trigger a duplicate-package warning" "$root5"
assert_agp_platform_path_lookup "AGP resolves the repaired alias root by path" \
  "$root5" "android-DEV" "$fixture_codename" 1

# ---------------------------------------------------------------------------
# Case 6: predicate semantics -- never delete what a job needs, and fail closed.
# ---------------------------------------------------------------------------
step "case 6: presence semantics and fail-closed behaviour"

# A preview bundle unpacked onto the stable directory name (the image-level mistake
# the presence check exists for) must read as not-installed for 37.2, and the stable
# converge pass must drop it instead of building against it.
root6="$tmp/sdk-squatting"
mkdir -p "$root6/platforms"
make_stub "$root6" "$fixture_stable" "$fixture_codename" "37.2"
check 1 "a codename-bearing platform does not answer a stable 37.2 request" \
  check_installed "$root6" "37.2" "platforms;$fixture_stable"
with_root "$root6" magisk_android_converge_platform_identity "37.2" optional >/dev/null
check 1 "the stable converge pass removed the preview squatting on the stable name" \
  test -e "$root6/platforms/$fixture_stable"

# A preview request whose identity is nowhere on disk must fail closed rather than
# build against stable metadata (that is what stamped android:testOnly).
root7="$tmp/sdk-missing-preview"
mkdir -p "$root7/platforms"
make_stub "$root7" "$fixture_stable" "" "37.2"
check 1 "a preview request with no matching platform fails closed" \
  with_root "$root7" magisk_android_converge_platform_identity "DEV" required

# A codename-free platform cannot answer a preview request even under the requested
# directory name.
root8="$tmp/sdk-mislabeled"
mkdir -p "$root8/platforms"
make_stub "$root8" "android-DEV" "" "37.2"
check 1 "a codename-free platform does not answer the DEV request" \
  check_installed "$root8" "DEV" "$(preview_package_for "DEV")"
check 1 "a DEV directory without a codename fails closed instead of building" \
  with_root "$root8" magisk_android_converge_platform_identity "DEV" required

# ---------------------------------------------------------------------------
# Case 7: the template must stay version-agnostic.
# ---------------------------------------------------------------------------
step "case 7: no hardcoded preview version in the template"

# Comment lines may quote real package ids as evidence; what must not depend on a beta
# version is the code. So both greps ignore comment-only lines.
beta_code="$(grep -vE '^[[:space:]]*#' "$android_yml")"
if printf '%s\n' "$beta_code" | grep -n "android-38\.0-beta1" >/dev/null; then
  bad "android.yml still hardcodes a concrete beta platform directory in code:"
  printf '%s\n' "$beta_code" | grep -n "android-38\.0-beta1" >&2
else
  ok "android.yml contains no android-38.0-beta1 literal"
fi
beta_literals="$(printf '%s\n' "$beta_code" | grep -oE 'android-3[0-9]\.0-beta[0-9]+' | sort -u | tr '\n' ' ')"
if [ "$beta_literals" = "android-38.0-beta2 " ]; then
  ok "the only beta literal left is the MAGISK_ANDROID_PREVIEW_PACKAGE default"
else
  bad "unexpected beta literals in android.yml: [${beta_literals:-none}]"
fi
# shellcheck disable=SC2016  # the $ANDROID_HOME below is a literal pattern, not a use
alias_lines="$(grep -nE 'ln -s |rm -rf "\$ANDROID_HOME/platforms' "$android_yml" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
if [ -n "$alias_lines" ]; then
  bad "android.yml still creates a symlink alias or rm -rf's a platform path outright:"
  printf '%s\n' "$alias_lines" >&2
else
  ok "android.yml contains no symlink alias and no unconditional rm -rf of android-DEV"
fi
if grep -qE '^[[:space:]]*MAGISK_ANDROID_PREVIEW_PACKAGE:' "$android_yml"; then
  ok "MAGISK_ANDROID_PREVIEW_PACKAGE is declared in the anchor variables"
else
  bad "MAGISK_ANDROID_PREVIEW_PACKAGE is not declared as an anchor variable"
fi

# ---------------------------------------------------------------------------
# Case 8: nothing outside a channel root was touched.
# ---------------------------------------------------------------------------
step "case 8: the legacy shared root and the fixture SDK are untouched"

legacy_witness_after="$(layout_snapshot "$sdk_base/platforms")"
if [ "$legacy_witness_before" = "$legacy_witness_after" ]; then
  ok "the legacy shared platforms/ still holds every platform it started with: $legacy_witness_after"
else
  bad "a destructive pass reached the legacy shared root: before [$legacy_witness_before] after [$legacy_witness_after]"
  dump_layout "$sdk_base"
fi
fixture_witness_after="$(layout_snapshot "$fixture_platforms")"
if [ "$fixture_witness_after" = "$fixture_witness_before" ]; then
  ok "the fixture SDK $fixture_platforms was only read, never written"
else
  bad "THE FIXTURE SDK WAS MUTATED: before [$fixture_witness_before] after [$fixture_witness_after]" >&2
fi

# ---------------------------------------------------------------------------
step "result"
if [ "$failures" -ne 0 ]; then
  printf '%s of %s assertions failed.\n' "$failures" "$checks" >&2
  for root in "$root_dev" "$root_beta2" "$root_version" "$root_stable" "$root1" "$root1b" "$root2" \
    "$root4" "$root5" "$root6" "$root7" "$root8" "$sdk_base"; do
    [ -d "$root/platforms" ] || continue
    dump_layout "$root"
  done
  exit 1
fi
printf 'android SDK channel isolation contract holds: %s/%s assertions passed\n' "$checks" "$checks"
