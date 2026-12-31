#!/usr/bin/env bash
# Single source of truth for the calendar versionName (fleet decision
# 2026-12-31): shape yy.m.d with no zero padding, always evaluated in
# Asia/Shanghai. Consumers inject this as -PversionName (android:build
# opt-in MAGISK_CALVER_TODAY=1) or take it from
# release/resolve_play_release.sh on branch-driven Play tracks. The date
# must never come from UTC sources like CI_PIPELINE_CREATED_AT (CST
# 00:00-08:00 would render yesterday's date).
set -euo pipefail
TZ=Asia/Shanghai date +%y.%-m.%-d
