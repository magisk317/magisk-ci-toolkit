#!/usr/bin/env bash
# SC2016: this guard matches Actions expression literals (${{ ... }}) verbatim,
# it does not want them expanded.
# shellcheck disable=SC2016
set -euo pipefail

usage() {
  echo "usage: $0 --root CONSUMER_ROOT" >&2
  exit 2
}

root_dir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) root_dir="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done
[[ -n "$root_dir" ]] || usage
root_dir="$(cd "$root_dir" && pwd)"
ci_file="$root_dir/.gitlab-ci.yml"
[[ -f "$ci_file" ]] || { echo "missing $ci_file" >&2; exit 1; }

sha_regex='^[0-9a-fA-F]{40}$'
ref="$(sed -nE 's/^[[:space:]]*MAGISK_CI_TOOLKIT_REF:[[:space:]]*"?([^"[:space:]]+)"?[[:space:]]*$/\1/p' "$ci_file" | head -n 1)"
ref="${ref#\'}"; ref="${ref%\'}"  # single quotes are the consumer-side bun-fmt house style
[[ "$ref" =~ $sha_regex ]] || { echo "toolkit ref must be one full SHA, got: $ref" >&2; exit 1; }
expected_ref="$(printf '%s' "$ref" | tr '[:upper:]' '[:lower:]')"

# A settings-level CI/CD variable (project or group) is expanded in front of the
# .gitlab-ci.yml `variables:` keyword, so the value this job actually runs with
# can differ from the pin the repository declares — silently, with the includes
# still coming from the declared ref. Without this comparison the script prints
# the declared pin and passes while the checkout behind it is an older toolkit.
if [ -n "${MAGISK_CI_TOOLKIT_REF:-}" ]; then
  runtime_ref="$(printf '%s' "$MAGISK_CI_TOOLKIT_REF" | tr '[:upper:]' '[:lower:]')"
  if [ "$runtime_ref" != "$expected_ref" ]; then
    echo "runtime MAGISK_CI_TOOLKIT_REF ($MAGISK_CI_TOOLKIT_REF) overrides the ref declared in $ci_file ($expected_ref): a project/group settings variable is taking precedence over the YAML" >&2
    exit 1
  fi
fi

mapfile -t refs < <(awk '
  /project:[[:space:]]*magisk3171\/shared\/magisk-ci-toolkit/ { seen=1; next }
  seen && /ref:/ { sub(/^[^:]*:[[:space:]]*/, ""); gsub(/["\047[:space:]]/, ""); print; seen=0 }
' "$ci_file")
(( ${#refs[@]} > 0 )) || { echo "no toolkit includes found" >&2; exit 1; }
for include_ref in "${refs[@]}"; do
  [[ "$include_ref" == "$ref" ]] || { echo "include ref differs: $include_ref != $ref" >&2; exit 1; }
done

resolver="$root_dir/scripts/resolve_ci_toolkit.sh"
if [[ -f "$resolver" ]]; then
  fallback="$(sed -nE 's/^TOOLKIT_REF="\$\{MAGISK_CI_TOOLKIT_REF:-([^}]*)\}"$/\1/p' "$resolver")"
  [[ "$fallback" == "$ref" ]] || { echo "resolver fallback differs: $fallback != $ref" >&2; exit 1; }
fi

action="$root_dir/.github/actions/resolve-ci-toolkit/action.yml"
if [[ -f "$action" ]]; then
  action_ref="$(sed -nE "s/^[[:space:]]*default:[[:space:]]*['\"]?([0-9a-fA-F]{40})['\"]?[[:space:]]*$/\1/p" "$action")"
  if [[ -n "$action_ref" && "$action_ref" != "$ref" ]]; then
    echo "GitHub action ref differs: $action_ref != $ref" >&2
    exit 1
  fi
fi

# The GitHub side has to run against the same toolkit commit the GitLab
# includes do. Each pattern below is a live code path on GitHub, not a comment:
#   * `uses: <repo>/magisk-ci-toolkit/<path>@<ref>` selects which reusable
#     workflow body or composite action the runner fetches;
#   * a `ref:` / `toolkit_ref:` input right after such a call selects which
#     toolkit checkout the job clones and runs scripts from;
#   * `git clone ... --branch <name> magisk-ci-toolkit.git` follows a moving
#     ref, so the pipeline changes behaviour with no commit in this repository.
# verify_toolkit_pin.sh used to cover only the GitLab includes, which is how
# xinyi-relay shipped GitHub workflows against an older toolkit for a whole
# release without anything noticing.
github_pins=0
dynamic_refs=0
if [[ -d "$root_dir/.github" ]]; then
  mapfile -t github_files < <(find "$root_dir/.github" -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
  for file in "${github_files[@]}"; do
    # 1. Cross-repository `uses:` of toolkit workflows and actions.
    while IFS= read -r pinned; do
      [[ -n "$pinned" ]] || continue
      github_pins=$((github_pins + 1))
      pinned_lower="$(printf '%s' "$pinned" | tr '[:upper:]' '[:lower:]')"
      if [[ ! "$pinned" =~ $sha_regex ]]; then
        echo "GitHub uses ref must be one full toolkit SHA, got: $pinned ($file)" >&2
        exit 1
      fi
      if [[ "$pinned_lower" != "$expected_ref" ]]; then
        echo "GitHub uses ref differs: $pinned != $ref ($file)" >&2
        exit 1
      fi
    done < <(grep -hoE 'uses:[[:space:]]*[^ ]*magisk-ci-toolkit/[^ ]*@[^ "[:space:]]+' "$file" | sed -E 's#.*@##')

    # 2. The toolkit ref handed to the step that resolves the toolkit. Only
    # look at ref/toolkit_ref lines that follow such a call, otherwise an
    # unrelated `with: ref:` (a checkout of a branch, say) is a false positive.
    while IFS= read -r passed; do
      [[ -n "$passed" ]] || continue
      case "$passed" in
        '${{'*)
          dynamic_refs=$((dynamic_refs + 1))
          continue
          ;;
      esac
      github_pins=$((github_pins + 1))
      passed_lower="$(printf '%s' "$passed" | tr '[:upper:]' '[:lower:]')"
      if [[ ! "$passed" =~ $sha_regex ]]; then
        echo "GitHub toolkit ref must be one full SHA, got: $passed ($file)" >&2
        exit 1
      fi
      if [[ "$passed_lower" != "$expected_ref" ]]; then
        echo "GitHub toolkit ref differs: $passed != $ref ($file)" >&2
        exit 1
      fi
    done < <(awk '
      /(uses:[[:space:]]*[^[:space:]]*magisk-ci-toolkit[^[:space:]]*@)|(uses:[[:space:]]*[^[:space:]]*resolve-ci-toolkit)/ { window = 4; next }
      window > 0 && /^[[:space:]]*(ref|toolkit_ref):/ {
        sub(/^[[:space:]]*(ref|toolkit_ref):[[:space:]]*/, "")
        gsub(/^["'\'']|["'\'']$/, "")
        print
      }
      window > 0 { window-- }
    ' "$file")

    # 3. A toolkit clone must never track a branch or a tag name. Checked per
    # line, so an unrelated `git clone` of another repository in the same file
    # cannot trip it.
    while IFS= read -r clone_line; do
      [[ -n "$clone_line" ]] || continue
      cloned_ref="$(printf '%s' "$clone_line" | sed -nE 's#.*--branch[=:]?[[:space:]]*([^ "[:space:]]+).*#\1#p')"
      if [[ ! "$cloned_ref" =~ $sha_regex ]]; then
        echo "GitHub clones the toolkit without a pinned 40-character --branch SHA: $clone_line ($file)" >&2
        exit 1
      fi
      github_pins=$((github_pins + 1))
      if [[ "$(printf '%s' "$cloned_ref" | tr '[:upper:]' '[:lower:]')" != "$expected_ref" ]]; then
        echo "GitHub toolkit clone ref differs: $cloned_ref != $ref ($file)" >&2
        exit 1
      fi
    done < <(grep -E 'clone[^#]*magisk-ci-toolkit|magisk-ci-toolkit[^#]*clone' "$file" || true)
  done
fi

# Everything above is local arithmetic on the consumer's own files: it proves
# the pin is *consistent*, never that the toolkit project still serves it. Two
# real breakages looked clean by those rules — magisk-build-logic pinned
# 28b7c310 and the rest of the fleet pinned eb1d0c3c, and both died when the
# toolkit project was deleted and recreated: one became an instant 404 that
# turned every pipeline into a 0-job config failure, the other stayed fetchable
# by SHA (refs/merge-requests/2/head plus uploadpack.allowAnySHA1InWant) and
# would have vanished at the next garbage collection without any earlier sign.
# This endpoint lists the branches and tags whose history contains the commit,
# so an empty answer means no ref is protecting the pin anymore.
verify_pin_reachable() {
  local base="$1" body code rc
  local -a auth=()
  if [[ -z "$base" ]]; then
    echo "note: empty toolkit probe URL; skipped the pin reachability probe" >&2
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "note: curl is unavailable; skipped the pin reachability probe" >&2
    return 0
  fi
  if [[ -n "${GITLAB_TOKEN:-}" ]]; then
    auth=(-H "PRIVATE-TOKEN: ${GITLAB_TOKEN}")
  elif [[ -n "${CI_JOB_TOKEN:-}" ]]; then
    auth=(-H "JOB-TOKEN: ${CI_JOB_TOKEN}")
  fi
  body="$(mktemp)"
  code="$(curl -s -o "$body" -w '%{http_code}' ${auth[@]+"${auth[@]}"} \
    "${base%/}/repository/commits/${expected_ref}/refs")"
  rc=$?
  if (( rc != 0 )); then
    # Cannot ask: no egress, TLS trouble, name not resolvable. The consistency
    # checks already ran, so warn instead of taking every build down.
    printf 'note: could not probe the toolkit project for %s (curl exit %s); skipped the reachability probe\n' "$expected_ref" "$rc" >&2
    rm -f "$body"
    return 0
  fi
  case "$code" in
    404)
      printf 'toolkit pin %s is not present in the toolkit project (HTTP 404 from %s): the commit was never pushed there or the project was recreated. Repin to a commit on the toolkit main branch.\n' "$expected_ref" "${base%/}" >&2
      rm -f "$body"
      return 1
      ;;
    200|000)
      # 000 is a non-HTTP transport (file:// in the tests); the body decides.
      if grep -q '"name"' "$body"; then
        rm -f "$body"
        return 0
      fi
      printf 'toolkit pin %s is on no branch or tag of the toolkit project (probe answered %s): it only stays fetchable while a merged merge-request ref and allowAnySHA1InWant hold it, so every include of it breaks silently at the next garbage collection or project recreation. Repin to a commit on the toolkit main branch.\n' "$expected_ref" "$body" >&2
      rm -f "$body"
      return 1
      ;;
    *)
      printf 'note: toolkit probe for %s returned HTTP %s; skipped the reachability probe\n' "$expected_ref" "$code" >&2
      rm -f "$body"
      return 0
      ;;
  esac
}

if [[ "${MAGISK_TOOLKIT_PIN_REACHABILITY:-on}" != off ]]; then
  probe_base="${MAGISK_CI_TOOLKIT_PROBE_URL-}"
  if [[ -z "$probe_base" && -n "${CI_API_V4_URL:-}" ]]; then
    probe_base="${CI_API_V4_URL%/}/projects/magisk3171%2Fshared%2Fmagisk-ci-toolkit"
  fi
  verify_pin_reachable "${probe_base:-https://gitlab.com/api/v4/projects/magisk3171%2Fshared%2Fmagisk-ci-toolkit}" || exit 1
fi

summary="$(printf 'CI toolkit pin verified: %s (%d includes, %d GitHub refs' "$ref" "${#refs[@]}" "$github_pins")"
if (( dynamic_refs > 0 )); then
  summary="$(printf '%s, %d dynamic refs not resolvable here' "$summary" "$dynamic_refs")"
fi
printf '%s)\n' "$summary"
