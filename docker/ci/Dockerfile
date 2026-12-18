# magisk-ci-toolkit CI images — one Dockerfile, one target per consumer class.
#
# Targets:
#   utility      — alpine + CI controller tooling (notifications, lint, release glue)
#   android-jdk  — temurin JDK + packaging tools for pure-JVM Android CI jobs
#   zygisk-rust  — rust + Android cross-compile prerequisites for the Zygisk module
#   webui-bun    — bun + the shell/jq tools the shared frontend scripts expect
#
# Version matrix: docker/ci/versions.env is the single source of truth. The
# build chain (.gitlab/ci/docker.yml) sources it and passes every ARG below as
# a build-arg; the defaults here only exist for standalone manual builds.
#
# Image tags follow the upstream base versions (Alpine / Temurin / Rust / Bun)
# instead of a private version scheme — see .gitlab/ci/docker.yml.

ARG ALPINE_VERSION=3.25
# NOTE: every ARG consumed by a FROM line must be declared here, before the
# first FROM — ARGs declared between stages are not in the global scope and
# resolve to empty in FROM lines (BuildKit behaviour, verified empirically).
ARG TEMURIN_TAG=27_35-jdk-resolute
ARG RUST_TAG=1.100.1-trixie
ARG BUN_TAG=1.5.0-alpine

# ---------------------------------------------------------------------------
# utility: same toolset the legacy docker/utility/Dockerfile baked, now one
# target among several. Consumers reference it via .magisk_utility_base.
# ---------------------------------------------------------------------------
FROM alpine:${ALPINE_VERSION} AS utility
# Network path for package operations: the CI runner injects the fleet proxy.
# Declaring the ARGs makes `--build-arg http_proxy=...` actually reach the RUN
# environment -- BuildKit silently drops build-args with no matching ARG, which
# is how a local build ended up with no proxy while the runner had one.
ARG http_proxy
ARG https_proxy
ARG no_proxy


# Pinned GitHub CLI version (static musl-compatible binary from upstream).

# Optional package-mirror override for the alpine repos. Empty (default) keeps
# the official CDN — correct for the overseas arm64 runner. The domestic amd64
# runner passes --build-arg ALPINE_MIRROR=<mirror> to cut apk add latency.
# The value must be the alpine repo ROOT including the /alpine path segment
# (e.g. https://mirrors.tuna.tsinghua.edu.cn/alpine), matching the convention
# used by mirror-fallback.sh; a trailing slash is tolerated.
ARG ALPINE_MIRROR=""
ARG GH_VERSION=2.63.2
# BuildKit injects TARGETARCH (amd64/arm64) automatically.
ARG TARGETARCH

# Pre-install essential utility, scripting and linting packages needed by
# CI controller jobs, notifications (TG/QQ), linting/testing, and catalog sync.
# Having them pre-baked avoids latency and network failures during apk add in CI.
COPY docker/ci/mirror-fallback.sh /usr/local/bin/mirror-fallback.sh
RUN if [ -n "$ALPINE_MIRROR" ]; then \
      sed -i "s|https\{0,1\}://dl-cdn.alpinelinux.org/alpine|${ALPINE_MIRROR%/}|g" /etc/apk/repositories; \
    fi \
    && apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    git \
    jq \
    python3 \
    openssl \
    coreutils \
    findutils \
    shellcheck \
    || /usr/local/bin/mirror-fallback.sh \
    ; apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    git \
    jq \
    python3 \
    openssl \
    coreutils \
    findutils \
    shellcheck

# Pre-bake the GitHub CLI. Alpine never packaged gh, so pull the official
# static release binary (works on musl) directly from upstream.
RUN case "${TARGETARCH:-amd64}" in \
      arm64) gh_arch=arm64 ;; \
      *) gh_arch=amd64 ;; \
    esac \
    && curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${gh_arch}.tar.gz" \
      | tar xz -C /usr/local/bin --strip-components=2 "gh_${GH_VERSION}_linux_${gh_arch}/bin/gh" \
    && chmod 0755 /usr/local/bin/gh \
    && gh --version

# ---------------------------------------------------------------------------
# android-jdk: the temurin image already ships JAVA_HOME, jpackage and jlink;
# add only the packaging tools the pure-JVM jobs used to apt-install per run.
# ---------------------------------------------------------------------------
FROM eclipse-temurin:${TEMURIN_TAG} AS android-jdk
# Network path for package operations: the CI runner injects the fleet proxy.
# Declaring the ARGs makes `--build-arg http_proxy=...` actually reach the RUN
# environment -- BuildKit silently drops build-args with no matching ARG, which
# is how a local build ended up with no proxy while the runner had one.
ARG http_proxy
ARG https_proxy
ARG no_proxy


# apt mirror root for the package layer below. Empty keeps the image defaults
# (right for a runner with a healthy route to the Ubuntu CDN); the domestic amd64
# runner passes a Chinese mirror because archive.ubuntu.com answers at tens of
# kB/s through its proxy and 503s mid-install.
ARG DEB_MIRROR=""
COPY docker/ci/mirror-fallback.sh /usr/local/bin/mirror-fallback.sh
COPY docker/ci/set-deb-mirror.sh /usr/local/bin/set-deb-mirror.sh
# The build network reaches mirrors through a proxy whose exit cannot reach
# security.ubuntu.com (IPv6-only CDN answers, no IPv6 route on the exit), so a
# default-sources update hangs and then 502s. Probe with a short timeout; on
# failure the fallback script rewrites the sources to a reachable mirror.
# ca-certificates is baked at its current version so job before_script blocks
# (e.g. .gitlab/ci/android.yml) that apt-install it find it already current:
# upgrading it during a job runs the Ubuntu 26.04 postinst, which prints
# 'rehash: warning: skipping ca-certificates.crt, it does not contain exactly
# one certificate or CRL' into every job log.
RUN { [ -z "$DEB_MIRROR" ] || /usr/local/bin/set-deb-mirror.sh "$DEB_MIRROR"; } \
    ; apt-get -o Acquire::http::Timeout=8 -o Acquire::https::Timeout=8 update -qq \
    || /usr/local/bin/mirror-fallback.sh \
    ; apt-get -o Acquire::Retries=3 update -qq \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    fakeroot \
    zip \
    unzip \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# zygisk-rust: the official rust image already carries git, curl and rustup;
# add the NDK-adjacent linkers/binutils the Zygisk job needs and pre-fetch the
# Android rust targets (the network-fragile step this target exists to kill).
# The NDK itself stays out: ensure_android_ndk.sh keeps managing it on the
# runner's persistent mount.
# ---------------------------------------------------------------------------
FROM rust:${RUST_TAG} AS zygisk-rust
# Network path for package operations: the CI runner injects the fleet proxy.
# Declaring the ARGs makes `--build-arg http_proxy=...` actually reach the RUN
# environment -- BuildKit silently drops build-args with no matching ARG, which
# is how a local build ended up with no proxy while the runner had one.
ARG http_proxy
ARG https_proxy
ARG no_proxy


# Keep in sync with MIPUSH_ZYGISK_RUST_TARGETS in MiPushFramework.
ARG ANDROID_RUST_TARGETS="aarch64-linux-android armv7-linux-androideabi i686-linux-android x86_64-linux-android"

# See the android-jdk stage: same apt mirror knob, debian sub-path here.
ARG DEB_MIRROR=""
COPY docker/ci/mirror-fallback.sh /usr/local/bin/mirror-fallback.sh
COPY docker/ci/set-deb-mirror.sh /usr/local/bin/set-deb-mirror.sh
RUN { [ -z "$DEB_MIRROR" ] || /usr/local/bin/set-deb-mirror.sh "$DEB_MIRROR"; } \
    ; apt-get -o Acquire::http::Timeout=8 -o Acquire::https::Timeout=8 update -qq \
    || /usr/local/bin/mirror-fallback.sh \
    ; apt-get -o Acquire::Retries=3 update -qq \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates \
    clang \
    lld \
    unzip \
    zip \
    && rm -rf /var/lib/apt/lists/* \
    && rustup target add ${ANDROID_RUST_TARGETS}

# ---------------------------------------------------------------------------
# webui-bun: bun's alpine image is minimal; add the tools the shared frontend
# scripts (ensure_bun.sh, frontend_build.sh) and git-based CI expect.
# ---------------------------------------------------------------------------
FROM oven/bun:${BUN_TAG} AS webui-bun

RUN apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    git \
    jq

# ---------------------------------------------------------------------------
# plugin-bun: same Bun base as webui-bun plus python3 for the NapGram plugin
# marketplace tooling (snippet/registry scripts that shell out to python).
# Kept separate so the lightweight webui-bun target stays lean.
# ---------------------------------------------------------------------------
FROM oven/bun:${BUN_TAG} AS plugin-bun

RUN apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    git \
    jq \
    python3
