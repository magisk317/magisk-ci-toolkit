#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: resolve_play_release.sh --package-name PACKAGE --version-file FILE --output FILE [--initial-version-code CODE]
EOF
  exit 2
}

package_name=''
version_file=''
output_file=''
initial_version_code=0
while (($#)); do
  case "$1" in
    --package-name) package_name="$2"; shift 2 ;;
    --version-file) version_file="$2"; shift 2 ;;
    --output) output_file="$2"; shift 2 ;;
    --initial-version-code) initial_version_code="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -n "$package_name" && -f "$version_file" && -n "$output_file" ]] || usage
[[ "$initial_version_code" =~ ^[0-9]+$ ]] || { echo "ERROR: invalid initial version code" >&2; exit 2; }

version_name="$(python3 - "$version_file" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r'^versionName\s*=\s*"([^"]+)"', text, re.MULTILINE)
if not match:
    raise SystemExit("versionName is missing")
print(match.group(1).removeprefix("v"))
PY
)"

tag="${CI_COMMIT_TAG:-}"
if [[ -z "$tag" && "${GITHUB_REF_TYPE:-}" == tag ]]; then
  tag="${GITHUB_REF_NAME:-}"
fi
track_override="${MAGISK_PLAY_TRACK_OVERRIDE:-}"
if [[ -n "$track_override" ]]; then
  case "$track_override" in
    alpha|beta|internal|production) track="$track_override" ;;
    *) echo "ERROR: unsupported Play track override: $track_override" >&2; exit 1 ;;
  esac
elif [[ -n "$tag" ]]; then
  if [[ "$tag" == *beta* ]]; then
    track=beta
  elif [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    track=production
  else
    echo "ERROR: unsupported release tag: $tag" >&2
    exit 1
  fi
elif [[ "${CI_COMMIT_BRANCH:-${GITHUB_REF_NAME:-}}" == beta ]]; then
  track=alpha
else
  echo "ERROR: Play release requires beta branch or a supported version tag" >&2
  exit 1
fi

# Opt-in calendar versionName for branch-driven resolutions (fleet decision
# 2026-12-31): MAGISK_CALVER_TODAY=1 swaps the base version name for the
# ci/today_version_name.sh value (Asia/Shanghai
# today, yy.m.d) so the alpha track follows the same daily calendar as the
# CI builds. Tag-driven and production resolutions keep reading the toml.
if [[ -z "$tag" && "$track" != production && "${MAGISK_CALVER_TODAY:-0}" == 1 ]]; then
  today_script="$(cd "$(dirname "${BASH_SOURCE[0]}")/../ci" && pwd)/today_version_name.sh"
  version_name="$(bash "$today_script")"
fi

ci_number="${CI_PIPELINE_IID:-${GITHUB_RUN_NUMBER:-}}"
if [[ "$track" != production ]]; then
  [[ "$ci_number" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: CI pipeline number is required for $track" >&2; exit 1; }
  version_name="${version_name}-${track}.${ci_number}"
fi

commit_count="$(git rev-list --first-parent --count HEAD 2>/dev/null || printf '0')"
[[ "$commit_count" =~ ^[0-9]+$ ]] || commit_count=0
fallback_code=$((commit_count + 1))
if (( initial_version_code > 0 && fallback_code <= initial_version_code )); then
  fallback_code=$((initial_version_code + 1))
fi

play_max=''
track_status=''
play_query_status=unavailable
if [[ -n "${ANDROID_PUBLISHER_CREDENTIALS:-}" ]]; then
  credentials_file="$(mktemp)"
  key_file="$(mktemp)"
  token_response="$(mktemp)"
  api_response="$(mktemp)"
  cleanup() { rm -f "$credentials_file" "$key_file" "$token_response" "$api_response"; }
  trap cleanup EXIT
  if [[ "$ANDROID_PUBLISHER_CREDENTIALS" == \{* ]]; then
    printf '%s' "$ANDROID_PUBLISHER_CREDENTIALS" > "$credentials_file"
  else
    printf '%s' "$ANDROID_PUBLISHER_CREDENTIALS" | base64 --decode > "$credentials_file" 2>/dev/null || true
  fi
  if python3 - "$credentials_file" "$key_file" >/dev/null <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
open(sys.argv[2], "w", encoding="utf-8").write(data["private_key"])
PY
  then
    client_email="$(python3 - "$credentials_file" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["client_email"])
PY
)"
    now="$(date +%s)"
    jwt_header='{"alg":"RS256","typ":"JWT"}'
    jwt_claims="{\"iss\":\"$client_email\",\"scope\":\"https://www.googleapis.com/auth/androidpublisher\",\"aud\":\"https://oauth2.googleapis.com/token\",\"iat\":$now,\"exp\":$((now + 3600))}"
    b64() { printf '%s' "$1" | openssl base64 -A | tr '+/' '-_' | tr -d '='; }
    unsigned="$(b64 "$jwt_header").$(b64 "$jwt_claims")"
    signature="$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign "$key_file" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
    token_status="$(curl -sS --retry 2 -X POST \
      -o "$token_response" -w '%{http_code}' https://oauth2.googleapis.com/token \
      -d grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer \
      --data-urlencode assertion="${unsigned}.${signature}")" || token_status=000
    access_token=''
    if [[ "$token_status" =~ ^2[0-9][0-9]$ ]]; then
      access_token="$(python3 - "$token_response" <<'PY' 2>/dev/null || true
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["access_token"])
PY
)"
    else
      echo "WARN: Play OAuth token request returned HTTP $token_status" >&2
    fi
    if [[ -n "$access_token" ]]; then
      api_root="https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${package_name}/edits"
      edit_status="$(curl -sS --retry 2 -X POST \
        -o "$api_response" -w '%{http_code}' \
        -H "Authorization: Bearer $access_token" -H 'Content-Type: application/json' \
        -d '{}' "$api_root")" || edit_status=000
      edit_id=''
      if [[ "$edit_status" =~ ^2[0-9][0-9]$ ]]; then
        edit_id="$(python3 - "$api_response" <<'PY' 2>/dev/null || true
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["id"])
PY
)"
      else
        echo "WARN: Play edits API returned HTTP $edit_status for $package_name; check Play Console app access for the service account" >&2
      fi
      if [[ -n "$edit_id" ]]; then
        tracks_status="$(curl -sS --retry 2 -H "Authorization: Bearer $access_token" \
          -o "$api_response" -w '%{http_code}' "$api_root/$edit_id/tracks")" || tracks_status=000
        tracks_json=''
        if [[ "$tracks_status" =~ ^2[0-9][0-9]$ ]]; then
          tracks_json="$(cat "$api_response")"
        else
          echo "WARN: Play tracks API returned HTTP $tracks_status for $package_name" >&2
        fi
        bundles_status="$(curl -sS --retry 2 -H "Authorization: Bearer $access_token" \
          -o "$api_response" -w '%{http_code}' "$api_root/$edit_id/bundles")" || bundles_status=000
        bundles_json=''
        if [[ "$bundles_status" =~ ^2[0-9][0-9]$ ]]; then
          bundles_json="$(cat "$api_response")"
        fi
        curl -fsS -X DELETE -H "Authorization: Bearer $access_token" "$api_root/$edit_id" >/dev/null 2>&1 || true
        if [[ -n "$tracks_json" || -n "$bundles_json" ]]; then
          play_max="$(python3 - "$tracks_json" "$bundles_json" <<'PY'
import json, sys
vcs = []
for raw in sys.argv[1:3]:
    if not raw:
        continue
    try:
        d = json.loads(raw)
    except Exception:
        continue
    for t in d.get("tracks", []):
        for r in t.get("releases", []):
            vcs.extend(int(x) for x in r.get("versionCodes", []))
    for b in d.get("bundles", []):
        if "versionCode" in b:
            vcs.append(int(b["versionCode"]))
print(max(vcs) if vcs else "")
PY
)"
          play_query_status=success
        fi
      fi
      # Probe App Bundle Explorer via generatedApks for unlinked/discarded releases.
      # Google Play permanently burns every uploaded versionCode; re-uploading
      # collides with "Version code X has already been used".
      # Probe applications/{packageName}/generatedApks/{code} until the first 404.
      if [[ "$play_query_status" == success ]]; then
        probe_base="${play_max:-$initial_version_code}"
        if [[ "$probe_base" =~ ^[0-9]+$ ]]; then
          probe_code=$((probe_base + 1))
          max_probes=100
          probes=0
          while (( probes < max_probes )); do
            gen_url="https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${package_name}/generatedApks/${probe_code}"
            gen_status="$(curl -sS --retry 1 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $access_token" "$gen_url" 2>/dev/null)" || gen_status=000
            if [[ "$gen_status" == "200" ]]; then
              echo "INFO: Found archived/withdrawn bundle with versionCode=$probe_code in Google Play" >&2
              play_max="$probe_code"
              probe_code=$((probe_code + 1))
              probes=$((probes + 1))
            elif [[ "$gen_status" == "404" ]]; then
              break
            else
              break
            fi
          done
        fi
      fi
      # Resolve the real review lifecycle of the target track's latest release
      # via the read-only per-track releases endpoint. The legacy edits->tracks
      # listing only echoes the configured release_status: a submission made
      # with release_status=completed keeps reporting "completed" while it is
      # still in review (or waiting in a managed publishing queue), so it can
      # never gate anything. This endpoint exposes releaseLifecycleState
      # (IN_REVIEW / APPROVED_NOT_PUBLISHED / PUBLISHED / ...), which is the
      # source of truth for "has the previous release gone live yet?".
      # The endpoint occasionally returns a transient empty {} body; retry.
      releases_url="https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${package_name}/tracks/${track}/releases"
      releases_json=''
      for _attempt in 1 2 3; do
        releases_status="$(curl -sS --retry 2 -H "Authorization: Bearer $access_token" \
          -o "$api_response" -w '%{http_code}' "$releases_url")" || releases_status=000
        if [[ "$releases_status" =~ ^2[0-9][0-9]$ ]]; then
          releases_json="$(cat "$api_response")"
          if printf '%s' "$releases_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if isinstance(d,dict) and "releases" in d else 1)' 2>/dev/null; then
            break
          fi
          echo "WARN: Play releases API returned an incomplete body (attempt $_attempt/3) for $package_name track $track" >&2
          releases_json=''
          sleep 2
        else
          echo "WARN: Play releases API returned HTTP $releases_status for $package_name track $track" >&2
          releases_json=''
          break
        fi
      done
      if [[ -n "$releases_json" ]]; then
        track_status="$(printf '%s' "$releases_json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
best_status = ""
best_vc = -1
for r in d.get("releases", []) or []:
    vcs = [a.get("versionCode") for a in (r.get("activeArtifacts") or []) if isinstance(a.get("versionCode"), int)]
    mx = max(vcs) if vcs else 0
    if mx > best_vc:
        best_vc = mx
        best_status = r.get("releaseLifecycleState", "")
print(best_status.removeprefix("RELEASE_LIFECYCLE_STATE_") if best_status else "")
')"
      fi
    fi
  fi
fi

if [[ "$play_query_status" == success ]]; then
  if [[ -n "$play_max" ]]; then
    version_code=$((play_max + 1))
  else
    version_code=$((initial_version_code + 1))
  fi
  if (( initial_version_code > 0 && version_code <= initial_version_code )); then
    version_code=$((initial_version_code + 1))
  fi
  if (( version_code < ${ci_number:-0} )); then version_code="$ci_number"; fi
  if (( version_code == 0 )); then version_code=1; fi
else
  version_code="$fallback_code"
  echo "WARN: Play version query unavailable for $package_name; using fallback versionCode=$version_code" >&2
fi

# Join the shared version axis. CI and CI-dist builds draw their versionCode
# from the allocator Worker (ci/allocate_version_code.sh), so a release that
# only floors on Play's burned scale can land BELOW the beta builds users
# already run (MiPush v1.1.2 resolved to 1625 under a 1682 beta on 2026-10-31).
# Allocate one idempotent code for this pipeline and keep the higher of the
# two: the allocator covers the CI axis, play_max+1 covers Play's burned
# scale (withdrawn and archived bundles included). No token wired -> old
# behaviour with a warning; a wired-but-failing allocator fails closed.
#
# The reverse gap matters just as much: when this release resolves ABOVE the
# allocator's high-water (the iid floor below keeps outrunning the allocator,
# since every pipeline burns an iid but only builds burn allocations), the
# release writes its scale back as the allocator's new floor. Otherwise CI
# builds keep drawing codes below this release forever — XposedSmsCode offered
# v3.4.4 (code 957, 2026-11-17) as an "update" over a newer CI build on
# allocator code 883 for exactly this reason. Write-back is raise-only on the
# worker and best-effort here: a failed re-seed warns and the next release
# retries it; it must never block shipping.
if [[ -n "${MAGISK_VERSION_ALLOCATOR_TOKEN:-}" && -n "${CI_PROJECT_NAME:-}" ]]; then
  axis_scope="${MAGISK_VERSION_SCOPE:-gitlab:${CI_PROJECT_ID:-0}:${CI_PIPELINE_IID:-0}}"
  axis_client="$(cd "$(dirname "${BASH_SOURCE[0]}")/../ci" && pwd)/allocate_version_code.sh"
  if allocated_code="$(bash "$axis_client" --project "$CI_PROJECT_NAME" --scope "$axis_scope")"; then
    if (( allocated_code > version_code )); then
      echo "version axis: release code raised $version_code -> $allocated_code (allocator scope=$axis_scope)" >&2
      version_code="$allocated_code"
    else
      echo "version axis: play scale $version_code above allocated $allocated_code; raising the allocator floor" >&2
      reseed_url="${MAGISK_VERSION_ALLOCATOR_URL:-https://version-allocator.android16.workers.dev}/seed"
      reseed_body="{\"project\":\"$CI_PROJECT_NAME\",\"seed\":$((version_code + 1))}"
      if curl -sS --max-time 20 --retry 2 --retry-delay 1 -X POST \
        -H "authorization: Bearer ${MAGISK_VERSION_ALLOCATOR_TOKEN}" \
        -H 'content-type: application/json' \
        -d "$reseed_body" "$reseed_url" 2>/dev/null | grep -q '"raised"'; then
        echo "version axis: allocator floor raised; next CI builds draw above $version_code" >&2
      else
        echo "WARN: allocator re-seed failed; CI builds may keep ranking below this release (scale=$version_code)" >&2
      fi
    fi
  else
    echo "ERROR: version allocator unreachable for $CI_PROJECT_NAME; failing closed instead of shipping a downgrade" >&2
    exit 1
  fi
elif [[ -z "${MAGISK_VERSION_ALLOCATOR_TOKEN:-}" ]]; then
  echo "WARN: MAGISK_VERSION_ALLOCATOR_TOKEN not set; release code stays on the Play scale only" >&2
fi

# Review gate, effective on every Play track (beta, production, alpha, ...).
# If the latest release on the target track has not gone live yet — it is
# still in review (IN_REVIEW) or approved but waiting for a managed publish
# (APPROVED_NOT_PUBLISHED) — flag the publish step to skip so we don't pile
# up submissions and pressure Play review. Rejected releases (NOT_APPROVED)
# and fully live releases (PUBLISHED) do not block. Override the matched
# states via MAGISK_PLAY_SKIP_STATUSES if needed.
skip_statuses="${MAGISK_PLAY_SKIP_STATUSES:-IN_REVIEW APPROVED_NOT_PUBLISHED}"
play_skip_release=0
if [[ -n "$track_status" && " $skip_statuses " == *" $track_status "* ]]; then
  play_skip_release=1
elif [[ "$play_query_status" != success ]]; then
  # Fail closed: an unresolved track status (Play API unreachable, service
  # account rejected, transient empty bodies exhausted) must never fall
  # through to a blind upload. A skipped publish is recoverable by re-running
  # the job; publishing during an API outage is not -- it can duplicate
  # submissions or resurrect a stale versionCode.
  track_status="PLAY_QUERY_FAILED"
  play_skip_release=1
  echo "ERROR: Play track status could not be resolved for $package_name track $track (query=${play_query_status}); refusing to publish (fail-closed)." >&2
fi

mkdir -p "$(dirname "$output_file")"
{
  printf 'MAGISK_PLAY_TRACK=%q\n' "$track"
  printf 'MAGISK_PLAY_VERSION_NAME=%q\n' "$version_name"
  printf 'MAGISK_PLAY_VERSION_CODE=%q\n' "$version_code"
  printf 'MAGISK_PLAY_QUERY_STATUS=%q\n' "$play_query_status"
  printf 'MAGISK_PLAY_TRACK_STATUS=%q\n' "$track_status"
  printf 'MAGISK_PLAY_SKIP_RELEASE=%q\n' "$play_skip_release"
} > "$output_file"
printf 'Resolved Play release: track=%s versionName=%s versionCode=%s query=%s trackStatus=%s skipRelease=%s\n' "$track" "$version_name" "$version_code" "$play_query_status" "$track_status" "$play_skip_release"
