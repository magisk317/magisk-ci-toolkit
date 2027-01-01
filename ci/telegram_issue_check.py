#!/usr/bin/env python3
"""Existence check for issue references in a release section.

The Telegram release notes link bare ``#N`` tokens through the renderer's
resolution ladder (explicit map > issue base > CI project URL). This tool
re-runs that ladder for the tag's changelog section and probes each resolved
URL on its host (see issue_probe).

Strictness ladder (CLI flag > environment > auto): outside CI — or with
MAGISK_RELEASE_ISSUE_LINK_STRICT=0/off — the tool always exits 0 and reports
dead links as WARN for visibility. Inside CI (auto) a reference the host
confirms DEAD, or one that no base or mapping can resolve, fails the run with
a DEAD verdict: a dead issue link in a release announcement is a content
defect, not an infrastructure hiccup. Network, token and rate-limit problems
stay UNVERIFIED/WARN and never fail, in either mode.

An unpinned token whose GitHub-default URL is alive is additionally checked
against the GitLab project (CI_PROJECT_URL); when BOTH hosts carry the number
existence cannot reveal which tracker the author meant. Strict mode treats
that ambiguity as a failure (AMBIGUOUS verdict) unless the run explicitly
accepts it via MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS=1 (or
--allow-ambiguous on). The sanctioned fixes stay declaring the project
tracker via MAGISK_TELEGRAM_ISSUE_BASE (either host) or pinning the number
in MAGISK_TELEGRAM_ISSUE_LINKS; lenient mode keeps reporting ambiguity as a
WARN.
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from urllib.parse import urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from telegram_issue_links import (  # noqa: E402
    ISSUE_RE,
    default_issue_base,
    normalize_base,
    parse_issue_map,
    resolve_issue_url,
)
from issue_probe import (  # noqa: E402,F401
    check_gitlab,
    check_github,
    check_url,
    curl_status,
    github_api_token,
    gitlab_auth_headers,
    resolve_strict_mode,
)


def alternative_gitlab_url(url: str, issue: str, project_url: str, base_declared: bool) -> str:
    """The GitLab-side URL to cross-check, or "" when no meaningful alternative exists.

    Only a GitHub-channel-default resolution of an UNPINNED token is ambiguous:
    an explicit MAGISK_TELEGRAM_ISSUE_BASE (any host) declares which tracker the
    project means, and a MAGISK_TELEGRAM_ISSUE_LINKS entry is resolved intent.
    """
    if base_declared or not project_url:
        return ""
    if urlparse(url).netloc != "github.com":
        return ""
    return project_url.rstrip("/") + "/-/issues/" + issue


def extract_section(text: str, tag: str) -> str | None:
    header = re.compile(r"^## \[" + re.escape(tag) + r"\]", re.MULTILINE)
    match = header.search(text)
    if not match:
        return None
    rest = text[match.end() :]
    nxt = re.search(r"^## \[", rest, re.MULTILINE)
    return rest[: nxt.start()] if nxt else rest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--changelog", required=True)
    parser.add_argument("--tag", required=True, help="changelog section tag, e.g. v1.1.5")
    parser.add_argument("--project-url", default=os.environ.get("CI_PROJECT_URL", ""))
    parser.add_argument("--issue-links", default=os.environ.get("MAGISK_TELEGRAM_ISSUE_LINKS", ""))
    parser.add_argument("--issue-base", default="")
    parser.add_argument("--timeout", type=int, default=8)
    parser.add_argument("--max-checks", type=int, default=40)
    parser.add_argument("--strict",
                        choices=("auto", "on", "off", "1", "0", "true", "false", "yes", "no"),
                        default="auto",
                        help="fail (exit 1) on confirmed-dead or unresolvable references; "
                             "auto = strict inside CI, lenient outside (env: "
                             "MAGISK_RELEASE_ISSUE_LINK_STRICT=0|1)")
    parser.add_argument("--allow-ambiguous",
                        choices=("on", "off", "1", "0", "true", "false", "yes", "no"),
                        default="",
                        help="accept both-trackers ambiguity instead of failing "
                             "(default: read MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS)")
    args = parser.parse_args()
    strict = resolve_strict_mode(args.strict, "MAGISK_RELEASE_ISSUE_LINK_STRICT")
    allow_raw = args.allow_ambiguous.strip().lower() or os.environ.get(
        "MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS", "").strip().lower()
    allow_ambiguous = allow_raw in ("1", "on", "true", "yes")

    try:
        issue_map = parse_issue_map(args.issue_links)
        base_raw = args.issue_base or default_issue_base()
        issue_base = normalize_base(base_raw) if base_raw else ""
        base_declared = bool(args.issue_base
                             or os.environ.get("MAGISK_TELEGRAM_ISSUE_BASE", "").strip())
        if args.project_url and not args.project_url.startswith("https://"):
            print(f"WARN: issue-link check: CI_PROJECT_URL is not HTTPS: {args.project_url}")
            return 0
        if not os.path.isfile(args.changelog):
            print(f"SKIP: issue-link check: no changelog at {args.changelog}")
            return 0
        with open(args.changelog, encoding="utf-8") as handle:
            text = handle.read()
        section = extract_section(text, args.tag)
        if section is None:
            print(f"SKIP: issue-link check: no '## [{args.tag}]' section in {args.changelog}")
            return 0
        tokens = list(dict.fromkeys(match.group(1) for match in ISSUE_RE.finditer(section)))
        if not tokens:
            print("PASS: issue-link check: no issue references in the release section")
            return 0

        ok = warns = skips = dead = ambiguous = 0
        capped = tokens[: args.max_checks]
        for issue in capped:
            url = resolve_issue_url(issue, issue_map, issue_base, args.project_url)
            if url is None:
                warns += 1
                dead += 1
                verdict = "DEAD" if strict else "WARN"
                print(f"{verdict}: #{issue} has no issue base, mapping or CI_PROJECT_URL to resolve against")
                continue
            verdict, detail = check_url(url, args.timeout)
            if verdict == "OK":
                ok += 1
                print(f"OK: #{issue} -> {url}")
                if issue not in issue_map:
                    alt = alternative_gitlab_url(url, issue, args.project_url, base_declared)
                    if alt:
                        alt_verdict, _alt_detail = check_url(alt, args.timeout)
                        if alt_verdict == "OK":
                            warns += 1
                            if strict and not allow_ambiguous:
                                ambiguous += 1
                                print(f"AMBIGUOUS: #{issue} exists on both trackers; rendered {url} "
                                      f"but {alt} also exists - pin MAGISK_TELEGRAM_ISSUE_LINKS "
                                      f"(or declare MAGISK_TELEGRAM_ISSUE_BASE), or accept with "
                                      f"MAGISK_RELEASE_ISSUE_LINK_ALLOW_AMBIGUOUS=1")
                            else:
                                note = " (ambiguity explicitly allowed)" if allow_ambiguous else ""
                                print(f"WARN: #{issue} exists on both trackers; rendered {url} "
                                      f"but {alt} also exists - pin MAGISK_TELEGRAM_ISSUE_LINKS "
                                      f"(or declare MAGISK_TELEGRAM_ISSUE_BASE) to disambiguate{note}")
            elif verdict == "DEAD":
                warns += 1
                dead += 1
                label = "DEAD" if strict else "WARN"
                print(f"{label}: #{issue} -> {url}: {detail}")
            else:
                warns += 1
                print(f"WARN: #{issue} -> {url}: {detail}")
        for issue in tokens[args.max_checks :]:
            skips += 1
            print(f"WARN: #{issue} not checked (--max-checks {args.max_checks} reached)")
        if strict:
            print(f"Issue-link check: {ok} ok, {warns} warnings, {skips} skipped "
                  f"(strict: {dead} dead, {ambiguous} ambiguous)")
            return 1 if (dead or ambiguous) else 0
        print(f"Issue-link check: {ok} ok, {warns} warnings, {skips} skipped (non-blocking)")
    except Exception as exc:  # noqa: BLE001 — a broken checker must never break a release
        print(f"WARN: issue-link check aborted: {exc}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
