#!/usr/bin/env bash
set -euo pipefail

sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$sdk_root" || ! -d "$sdk_root/build-tools" ]]; then
  echo "ERROR: Android SDK build-tools directory is unavailable: ${sdk_root:-<unset>}" >&2
  exit 1
fi

build_tools_version="${MAGISK_ANDROID_BUILD_TOOLS_VERSION:-}"
if [[ -z "$build_tools_version" ]]; then
  for package in ${MAGISK_ANDROID_SDK_PACKAGES:-}; do
    case "$package" in
      'build-tools;'*) build_tools_version="${package#build-tools;}" ;;
      build-tools/*) build_tools_version="${package#build-tools/}" ;;
    esac
  done
fi
if [[ -z "$build_tools_version" ]]; then
  build_tools_version="$(find "$sdk_root/build-tools" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -n 1)"
fi
if [[ -z "$build_tools_version" || ! -d "$sdk_root/build-tools/$build_tools_version" ]]; then
  echo "ERROR: requested Android build-tools revision is unavailable: ${build_tools_version:-<unset>}" >&2
  exit 1
fi
build_tools_dir="$sdk_root/build-tools/$build_tools_version"
export MAGISK_ANDROID_BUILD_TOOLS_VERSION="$build_tools_version"

tool_prefix="${MAGISK_ARM_TOOL_PREFIX:-/usr/local/bin}"
for tool in aidl aapt2; do
  source_tool="$tool_prefix/$tool"
  if [[ ! -x "$source_tool" ]]; then
    echo "ERROR: ARM Android tool is unavailable: $source_tool" >&2
    exit 1
  fi

  dest="$build_tools_dir/$tool"
  # A previous job may already have installed this exact ARM binary here;
  # coreutils on the ARM runner refuses a same-file install ("Already
  # exists"), so treat that state as done instead of failing.
  if [[ -f "$dest" ]] && cmp -s "$source_tool" "$dest"; then
    echo "Using ARM $tool (already installed): $dest"
  else
    install -m 0755 "$source_tool" "$dest" || cmp -s "$source_tool" "$dest"
    echo "Using ARM $tool: $dest"
  fi
done

# AGP validates that the selected build-tools revision contains the binaries it
# may invoke (aapt, dexdump, d8, ...). On ARM only aidl and aapt2 are actually
# executed; the rest are checked for existence only. Backfill missing entries
# from the most complete sibling revision; version metadata is never copied.
reference="$build_tools_dir"
best="$(find "$reference" -mindepth 1 -maxdepth 1 | wc -l)"
for candidate in "$sdk_root"/build-tools/*; do
  [[ -d "$candidate" && "$candidate" != "$reference" ]] || continue
  count="$(find "$candidate" -mindepth 1 -maxdepth 1 | wc -l)"
  if [[ "$count" -gt "$best" ]]; then
    reference="$candidate"
    best="$count"
  fi
done

echo "Build-tools reference revision: $reference"
if [[ "$reference" != "$build_tools_dir" ]]; then
  for entry in "$reference"/*; do
    name="$(basename "$entry")"
    case "$name" in
      source.properties | package.xml | runtime.properties) continue ;;
    esac
    if [[ ! -e "$build_tools_dir/$name" ]]; then
      if [[ -d "$entry" ]]; then
        cp -R "$entry" "$build_tools_dir/$name"
      else
        install -m 0755 "$entry" "$build_tools_dir/$name"
      fi
      echo "Backfilled $name for AGP validation: $build_tools_dir/$name"
    fi
  done
fi

# AGP resolves AAPT2 from its Maven artifact and extracts it into Gradle's
# transform cache. On ARM that artifact is an x86 binary, so replacing only
# the SDK build-tools copy is insufficient. Keep the override in the caller's
# environment for every Gradle invocation in this job.
arm_aapt2="$build_tools_dir/aapt2"
if [[ ! -x "$arm_aapt2" ]]; then
  echo "ERROR: no ARM aapt2 was installed under $build_tools_dir" >&2
  exit 1
fi
# Keep the path in a named environment variable for scripts that need it.
export MAGISK_ANDROID_AAPT2_OVERRIDE="$arm_aapt2"

# Gradle maps org.gradle.project.* system properties to project properties.
# GRADLE_OPTS is inherited by Gradle TestKit and any future nested Gradle
# process, unlike a -P argument passed only to the outer wrapper.
gradle_aapt2_property="-Dorg.gradle.project.android.aapt2FromMavenOverride=$arm_aapt2"
if [[ " ${GRADLE_OPTS:-} " != *" $gradle_aapt2_property "* ]]; then
  export GRADLE_OPTS="${GRADLE_OPTS:-}${GRADLE_OPTS:+ }$gradle_aapt2_property"
fi

echo "Using ARM AAPT2 override: $arm_aapt2"
