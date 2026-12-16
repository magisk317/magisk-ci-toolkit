#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  release_notes.sh --tag <tag> --package-name <android-package> --output <file> [options]

Options:
  --changelog <file>           Changelog file. Default: docs/CHANGELOG.md
  --no-changelog               Skip the changelog section entirely (releases
                               with no changelog source, e.g. desktop builds).
  --source-repo <owner/repo>   GitHub source repository for badge and generated notes.
  --play-url <url>             Canonical Google Play listing URL.
  --no-play-link               Omit the Google Play badge.
  --gitlab-project-url <url>   GitLab project URL for the GitLab release badge.
  --generate-github-notes      Append GitHub generated release notes when gh is available.
  --section <title>            Heading for an extra section (repeatable, pairs
                               with --section-file).
  --section-file <file>        Body file for the preceding --section (repeatable).
  --table-head <c0|c1|...>     Pipe-separated table header. Emits the download
                               table when set.
  --table-abis <abi=short,...> Comma-separated rows: full ABI name = short badge
                               label (e.g. "arm64-v8a=arm64,universal=universal").
  --table-columns <spec,...>   Comma-separated columns: label|prefix|ext|color[|rows].
                               Asset name = <abi>_<prefix>_<tag>_release<ext>.
                               Empty prefix = column is cell-driven only. rows
                               (semicolon-separated ABI names) limits where the
                               column renders; other rows show an em dash.
  --table-cell <abi|col|file>  Explicit asset file for one cell (repeatable),
                               overrides the name formula; {tag_no_v} expands
                               to the tag without its leading "v".
  --table-source <s>           github | gitlab (base URL source; default github).
  --table-base-url <url>       Override the computed asset base URL.
EOF
}

tag_name=""
package_name=""
output_file=""
changelog_file="docs/CHANGELOG.md"
no_changelog="false"
source_repo=""
play_url=""
show_play_link="true"
gitlab_project_url=""
generate_github_notes="false"
table_head=""
table_abis=""
table_columns=""
table_source="github"
table_base_url=""
section_titles=()
section_files=()
table_cells=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      tag_name="${2:-}"
      shift 2
      ;;
    --package-name)
      package_name="${2:-}"
      shift 2
      ;;
    --output)
      output_file="${2:-}"
      shift 2
      ;;
    --changelog)
      changelog_file="${2:-}"
      shift 2
      ;;
    --no-changelog)
      no_changelog="true"
      shift
      ;;
    --section)
      section_titles+=("${2:-}")
      shift 2
      ;;
    --section-file)
      section_files+=("${2:-}")
      shift 2
      ;;
    --table-head)
      table_head="${2:-}"
      shift 2
      ;;
    --table-abis)
      table_abis="${2:-}"
      shift 2
      ;;
    --table-columns)
      table_columns="${2:-}"
      shift 2
      ;;
    --table-source)
      table_source="${2:-}"
      shift 2
      ;;
    --table-base-url)
      table_base_url="${2:-}"
      shift 2
      ;;
    --table-cell)
      table_cells+=("${2:-}")
      shift 2
      ;;
    --source-repo)
      source_repo="${2:-}"
      shift 2
      ;;
    --play-url)
      play_url="${2:-}"
      shift 2
      ;;
    --no-play-link)
      show_play_link="false"
      shift
      ;;
    --gitlab-project-url)
      gitlab_project_url="${2:-}"
      shift 2
      ;;
    --generate-github-notes)
      generate_github_notes="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage
      exit 2
      ;;
  esac
done

if [[ -z "$tag_name" || -z "$package_name" || -z "$output_file" ]]; then
  usage
  exit 2
fi
if [[ "${#section_titles[@]}" -ne "${#section_files[@]}" ]]; then
  echo "ERROR: --section and --section-file counts differ" >&2
  exit 2
fi
if [[ "$no_changelog" != "true" && ! -f "$changelog_file" ]]; then
  echo "ERROR: changelog not found: $changelog_file" >&2
  exit 1
fi

release_name="$tag_name"
notes_dir="$(dirname "$output_file")"
mkdir -p "$notes_dir"
changelog_extract="$(mktemp)"
trap 'rm -f "$changelog_extract"' EXIT

if [[ -z "$play_url" ]]; then
  play_url="https://play.google.com/store/apps/details?id=${package_name}"
fi

cat > "$output_file" <<'EOF'
<div align="center">
EOF
# Every channel badge comes from the same shields.io "for-the-badge" family so
# the row renders at one uniform height; the official Google Play PNG is a
# different aspect ratio and made the GitLab badge look undersized next to it.
badge_height="28"
if [[ "$show_play_link" == "true" ]]; then
  cat >> "$output_file" <<EOF
  <a href="${play_url}">
    <img src="https://img.shields.io/badge/Get%20it%20on-Google%20Play-00C853?style=for-the-badge&logo=googleplay&logoColor=white" alt="Get it on Google Play" height="${badge_height}"/>
  </a>
EOF
fi
if [[ -n "$source_repo" ]]; then
  cat >> "$output_file" <<EOF
  <a href="https://github.com/${source_repo}/releases/tag/${tag_name}">
    <img src="https://img.shields.io/badge/Get%20it%20on-GitHub-181717?style=for-the-badge&logo=github&logoColor=white" alt="Get it on GitHub" height="${badge_height}"/>
  </a>
EOF
fi
if [[ -n "$gitlab_project_url" ]]; then
  gitlab_project_url="${gitlab_project_url%/}"
  cat >> "$output_file" <<EOF
  <a href="${gitlab_project_url}/-/releases/${tag_name}">
    <img src="https://img.shields.io/badge/Get%20it%20on-GitLab-FC6D26?style=for-the-badge&logo=gitlab&logoColor=white" alt="Get it on GitLab" height="${badge_height}"/>
  </a>
EOF
fi
cat >> "$output_file" <<'EOF'
</div>

EOF

if [[ "$no_changelog" != "true" ]]; then
  if ! awk -v version="$release_name" '
    $0 == "---" && found { exit }
    found { print; next }
    index($0, "## [" version "]") == 1 { found = 1; print; next }
    END { if (!found) exit 1 }
  ' "$changelog_file" > "$changelog_extract"; then
    echo "ERROR: no changelog entry for $release_name in $changelog_file" >&2
    exit 1
  fi

  # Without a trailing "---" the extract keeps going and the notes end up
  # carrying every older release entry, so refuse to build them.
  heading_count="$(grep -c '^## \[' "$changelog_extract" || true)"
  if [[ "${heading_count:-0}" -gt 1 ]]; then
    echo "ERROR: the $release_name entry in $changelog_file is not closed by a '---' separator." >&2
    echo "       The release notes would also carry $((heading_count - 1)) older entry/entries:" >&2
    grep -n '^## \[' "$changelog_extract" | sed 's/^/       /' >&2
    echo "       Add the separator after the entry (before the next '## [vX.Y.Z]' heading)." >&2
    exit 1
  fi

  generated_notes=""
  if [[ "$generate_github_notes" == "true" && -n "$source_repo" ]] && command -v gh >/dev/null 2>&1; then
    previous_tag=""
    compare_range="$(sed -nE 's#.*compare/([^[:space:]]+)\.\.\.([^[:space:]]+).*#\1 \2#p' "$changelog_extract" | head -n 1)"
    if [[ -n "$compare_range" ]]; then
      read -r previous_tag compare_to <<< "$compare_range"
      if [[ "$compare_to" != "$tag_name" ]]; then
        previous_tag=""
      fi
    fi
    if [[ -z "$previous_tag" ]]; then
      previous_tag="$(git describe --tags --abbrev=0 "${tag_name}^{commit}^" 2>/dev/null || true)"
    fi
    generate_args=(-X POST -f "tag_name=${tag_name}")
    if [[ -n "$previous_tag" ]]; then
      generate_args+=(-f "previous_tag_name=${previous_tag}")
    fi
    generated_notes="$(gh api "repos/${source_repo}/releases/generate-notes" \
      "${generate_args[@]}" \
      --jq '.body' 2>/dev/null || true)"
    if [[ -n "$generated_notes" ]]; then
      sed -i '/^[[:space:]]*>[[:space:]]*Full Changelog:/d' "$changelog_extract"
    fi
  fi

  cat "$changelog_extract" >> "$output_file"
  if [[ -n "$generated_notes" ]]; then
    printf '\n%s\n' "$generated_notes" >> "$output_file"
  fi
fi

# Extra fixed sections (desktop upgrade notice, backend image pin, ...). Each
# pair renders as "## <title>" followed by the file body verbatim.
for i in "${!section_titles[@]}"; do
  {
    printf '\n## %s\n\n' "${section_titles[$i]}"
    cat "${section_files[$i]}"
    printf '\n'
  } >> "$output_file"
done

# Download table (ported from MiPush's append_download_table, parameterized):
# rows = --table-abis, columns = --table-columns, asset name is always
# <abi>_<prefix>_<tag>_release<ext> against the github or gitlab base URL.
append_download_table() {
  local base_url abi message label badge_label prefix suffix color rows badge_url asset_url cell_file
  local -a abis=()
  local -a abi_short=()
  local spec short
  IFS=',' read -ra abi_pairs <<< "$table_abis"
  for spec in "${abi_pairs[@]}"; do
    abi="${spec%%=*}"
    short="${spec#*=}"
    abis+=("$abi")
    abi_short+=("$short")
  done
  local -a assets=()
  IFS=',' read -ra asset_specs <<< "$table_columns"
  for spec in "${asset_specs[@]}"; do
    assets+=("$spec")
  done
  local tag_no_v="${tag_name#v}"

  if [[ -n "$table_base_url" ]]; then
    base_url="${table_base_url%/}"
  elif [[ "$table_source" == "gitlab" ]]; then
    base_url="${gitlab_project_url%/}/-/releases/${tag_name}/downloads"
  else
    base_url="https://github.com/${source_repo}/releases/download/${tag_name}"
  fi

  # Look up an explicit --table-cell override: "<abi>|<column-label>|<file>".
  # {tag_no_v} in the file name expands to the tag without its leading "v".
  cell_lookup() {
    local row="$1" col="$2" entry cell_row cell_col cell_file
    for entry in "${table_cells[@]:-}"; do
      IFS='|' read -r cell_row cell_col cell_file <<< "$entry"
      if [[ "$cell_row" == "$row" && "$cell_col" == "$col" ]]; then
        RN_CELL_FILE="${cell_file//\{tag_no_v\}/$tag_no_v}"
        return 0
      fi
    done
    return 1
  }

  {
    printf '\n**Download based on your ABI:**\n\n'
    printf '| %s |\n' "$(sed 's/|/ | /g' <<< "$table_head")"
    local -a heads
    IFS='|' read -ra heads <<< "$table_head"
    printf '| :---'
    for _ in "${heads[@]:1}"; do printf ' | :---:'; done
    printf ' |\n'
    for i in "${!abis[@]}"; do
      abi="${abis[$i]}"
      message="${abi_short[$i]}"
      printf '| %s' "$abi"
      for spec in "${assets[@]}"; do
        # Column spec: label|prefix|ext|color[|rows] -- rows (semicolon-
        # separated ABI names) limits where the column renders; rows missing
        # from the list render as an em dash ("which asset classes a repo
        # does not have are simply not shown").
        IFS='|' read -r label prefix suffix color rows <<< "$spec"
        if [[ -n "$rows" && ",${rows//;/,}," != *",$abi,"* ]]; then
          printf ' | —'
          continue
        fi
        badge_label="${label//-/--}"
        RN_CELL_FILE=""
        if cell_lookup "$abi" "$label"; then
          asset_file="$RN_CELL_FILE"
        elif [[ -n "$prefix" ]]; then
          asset_file="${abi}_${prefix}_${tag_name}_release${suffix}"
        else
          printf ' | —'
          continue
        fi
        asset_url="${base_url}/${asset_file}"
        badge_url="https://img.shields.io/badge/${badge_label}-${message}-${color}?logo=android&logoColor=white"
        printf ' | [![%s-%s](%s)](%s)' "$label" "$message" "$badge_url" "$asset_url"
      done
      printf ' |\n'
    done
    printf '\n'
  } >> "$output_file"
}

if [[ -n "$table_head" ]]; then
  if [[ -z "$table_abis" || -z "$table_columns" ]]; then
    echo "ERROR: --table-head requires --table-abis and --table-columns" >&2
    exit 2
  fi
  append_download_table
fi

if [[ ! -s "$output_file" ]]; then
  echo "ERROR: generated release notes are empty: $output_file" >&2
  exit 1
fi
