#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 [path/to/package.json]" >&2
}

# Managed-install location: where the curl installer puts the binary this
# script controls. Detection and installation must agree on this path, or
# every call re-downloads and the job silently runs the image's preinstalled
# bun (1.4.4-installs-1.4.5 false-green, 2026-12-18).
bun_home() { printf '%s' "${BUN_INSTALL:-$HOME/.bun}"; }

ensure_bun() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local version
  version="$(bash "$here/resolve_bun_version.sh" "${1:-}")"
  local home
  home="$(bun_home)"
  local managed_bun="$home/bin/bun"

  # 1) Managed install first: it is the one we can keep pinned. When it
  #    already matches the request, it wins over any preinstalled bun.
  if [[ -x "$managed_bun" ]] && [[ "$("$managed_bun" --version 2>/dev/null || true)" == "$version" ]]; then
    export PATH="$home/bin:$PATH"
    hash -r 2>/dev/null || true
    return 0
  fi

  # 2) Exact match on whatever PATH resolves today: nothing to do.
  local have
  have="$(bun --version 2>/dev/null || true)"
  if [[ "$have" == "$version" ]]; then
    return 0
  fi

  # If bun is already available but the exact version differs, install the
  # requested one. If installation tooling is missing (common in minimal
  # Alpine images that already ship bun), warn and keep the pre-installed
  # version rather than hard-failing — but say the pin is NOT satisfied.
  if [[ -n "$have" ]]; then
    echo "bun $have is installed; requested $version." >&2
    if ! command -v npm >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1; then
      echo "WARNING: no npm/curl to install bun@$version; using pre-installed bun $have (pin NOT satisfied)." >&2
      return 0
    fi
  fi

  echo "Installing bun@$version" >&2
  local registry_args=()
  if [[ -n "${BUN_CONFIG_REGISTRY:-}" ]]; then
    registry_args+=("--registry=$BUN_CONFIG_REGISTRY")
  fi
  if command -v npm >/dev/null 2>&1; then
    npm install --global --no-audit --no-fund --force "${registry_args[@]}" "bun@$version"
  elif command -v curl >/dev/null 2>&1 && command -v bash >/dev/null 2>&1; then
    export BUN_INSTALL="$home"
    curl -fsSL https://bun.sh/install | bash -s "bun-v$version"
    export PATH="$home/bin:$PATH"
  else
    echo "ensure_bun: cannot install bun without npm or curl+bash" >&2
    return 1
  fi

  # Verify the binary the caller will actually run. (A bash subprocess
  # exporting PATH proves nothing to its parent; callers that invoke this
  # script must do the paired export themselves, as frontend_build.sh does.)
  hash -r 2>/dev/null || true
  local got
  got="$(bun --version 2>/dev/null || true)"
  if [[ "$got" != "$version" ]]; then
    echo "ensure_bun: expected bun $version after install, PATH resolves '${got:-none}' at '$(command -v bun || echo none)'" >&2
    return 1
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  ensure_bun "$@"
fi
