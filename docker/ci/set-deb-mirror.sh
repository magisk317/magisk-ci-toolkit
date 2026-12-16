#!/bin/sh
# Pin apt to a chosen mirror BEFORE the first package operation.
#
# Why this exists on top of mirror-fallback.sh: the fallback only runs once a
# default-sources operation has already failed, but the domestic amd64 runner
# fails later than that -- `apt-get update` against the default Ubuntu CDN does
# answer, then the install fetch crawls at tens of kB/s through the fleet proxy
# and intermittently 503s on a .deb (job 19041187721, 2026-12-16: 19.9 MB in
# 5m53s, libpsl5t64.deb 503). Choosing the mirror up front avoids that path.
#
# Argument: the mirror ORIGIN, i.e. scheme://host with no path, e.g.
#   http://mirrors.tuna.tsinghua.edu.cn
# The original source path is kept, so deb.debian.org/debian becomes
# <origin>/debian and archive.ubuntu.com/ubuntu becomes <origin>/ubuntu -- the
# layout every Chinese distro mirror uses. Only sources pointing at the hosts
# the base images ship by default are rewritten; third-party entries (adoptium,
# nodesource, ...) keep their origin so their signing keys stay valid.
set -eu

MIRROR_ORIGIN="${1:?usage: set-deb-mirror.sh <mirror-origin, e.g. http://mirror.example.org>}"
MIRROR_ORIGIN="${MIRROR_ORIGIN%/}"
case "$MIRROR_ORIGIN" in
  http://*|https://*) ;;
  *) echo "set-deb-mirror: '$MIRROR_ORIGIN' is not an http(s) origin" >&2; exit 1 ;;
esac
case "${MIRROR_ORIGIN#*://}" in
  */*) echo "set-deb-mirror: '$MIRROR_ORIGIN' must not carry a path (the source path is preserved)" >&2; exit 1 ;;
esac

# Only needed to complete an origin-only source URI; see default_subpath below.
OS_RELEASE=""
for cand in /etc/os-release /usr/lib/os-release; do
  [ -r "$cand" ] && { OS_RELEASE="$cand"; break; }
done
ID=""
CODENAME=""
if [ -n "$OS_RELEASE" ]; then
  # shellcheck disable=SC1090
  . "$OS_RELEASE"
fi
case "${ID:-}" in
  ubuntu) DEFAULT_SUBPATH="/ubuntu" ;;
  debian) DEFAULT_SUBPATH="/debian" ;;
  *) DEFAULT_SUBPATH="" ;;
esac

SOURCE_FILES=""
for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
  [ -f "$f" ] && SOURCE_FILES="$SOURCE_FILES $f"
done
[ -n "$SOURCE_FILES" ] || { echo "set-deb-mirror: no apt source files found" >&2; exit 1; }

REWRITTEN=0
# shellcheck disable=SC2086  # intentional word splitting: space-separated file list
for f in $SOURCE_FILES; do
  tmp="$f.set-deb-mirror.tmp"
  awk -v mirror="$MIRROR_ORIGIN" -v fallback="$DEFAULT_SUBPATH" '
    BEGIN {
      split("archive.ubuntu.com security.ubuntu.com ports.ubuntu.com " \
            "deb.debian.org security.debian.org", h, " ")
      for (i = 1; i <= length(h); i++) host[h[i]] = 1
    }
    function basehost(uri) { sub(/^[a-z+]+:\/\//, "", uri); sub(/\/.*$/, "", uri); return uri }
    function restpath(uri) { sub(/^[a-z+]+:\/\/[^/]+/, "", uri); return uri }
    function newuri(uri) {
      path = restpath(uri)
      if (path == "" || path == "/") path = fallback
      return mirror path
    }
    /^URIs:[ \t]*[^ \t]/ {
      lead = substr($0, 1, index($0, ":"))
      uri = substr($0, index($0, ":") + 1)
      sub(/^[ \t]+/, "", uri)
      sub(/[ \t]+$/, "", uri)
      if (basehost(uri) in host) { print lead " " newuri(uri); hit = 1; next }
      print; next
    }
    /^(deb|deb-src):[ \t]/ {
      uri = $2
      if (basehost(uri) in host) { print $1 " " newuri(uri); hit = 1; next }
      print; next
    }
    { print }
  ' "$f" > "$tmp"
  cmp -s "$tmp" "$f" || REWRITTEN=$((REWRITTEN + 1))
  mv "$tmp" "$f"
done

if [ "$REWRITTEN" = "0" ]; then
  echo "set-deb-mirror: no default-host source found to repoint; sources unchanged" >&2
  exit 0
fi
echo "set-deb-mirror: apt sources repointed to ${MIRROR_ORIGIN} (${REWRITTEN} file(s), ${ID:-unknown} ${CODENAME:-unknown})"
