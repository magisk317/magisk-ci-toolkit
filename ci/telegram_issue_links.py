#!/usr/bin/env python3
"""Render issue references as safe Telegram HTML links.

Resolution ladder for a bare ``#N`` token, first match wins:

1. an explicit ``MAGISK_TELEGRAM_ISSUE_LINKS`` entry (full URL; the only way
   to express a cross-project or cross-channel reference),
2. ``MAGISK_TELEGRAM_ISSUE_BASE`` when set, otherwise the release repository
   declared in ``MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY`` (the channel
   default: github.com links use GitHub's ``/issues/N`` shape, anything else
   is treated as GitLab-shaped ``/-/issues/N``),
3. ``CI_PROJECT_URL`` (the GitLab hosting project, historical fallback).

Tokens that resolve to nothing stay plain text. Everything else is
HTML-escaped, so the output is always valid Telegram ``parse_mode=HTML``.
"""
from __future__ import annotations

import argparse
import html
import os
import re
import sys
from urllib.parse import urlparse

ISSUE_RE = re.compile(r"(?<![A-Za-z0-9_/#])#([1-9][0-9]*)(?![A-Za-z0-9_])")
MAP_ITEM_RE = re.compile(r"^([1-9][0-9]*)=(https://[^,\s]+)$")


def parse_issue_map(raw: str) -> dict[str, str]:
    result: dict[str, str] = {}
    if not raw.strip():
        return result
    for item in raw.split(","):
        match = MAP_ITEM_RE.fullmatch(item.strip())
        if not match:
            raise ValueError(f"invalid issue link mapping: {item!r}")
        issue, url = match.groups()
        parsed = urlparse(url)
        if not parsed.netloc or parsed.scheme != "https":
            raise ValueError(f"issue link must be an absolute HTTPS URL: {url!r}")
        if parsed.path.rstrip("/").endswith("/issues"):
            raise ValueError(f"issue link mapping must include the issue number: {url!r}")
        result[issue] = url
    return result


def default_issue_base() -> str:
    """Channel default: explicit base env, else the GitHub release repository."""
    explicit = os.environ.get("MAGISK_TELEGRAM_ISSUE_BASE", "").strip()
    if explicit:
        return explicit
    repo = os.environ.get("MAGISK_ANDROID_RELEASE_GITHUB_REPOSITORY", "").strip()
    if repo:
        return f"https://github.com/{repo}"
    return ""


def normalize_base(base: str) -> str:
    base = base.strip().rstrip("/")
    parsed = urlparse(base)
    if not parsed.netloc or parsed.scheme != "https":
        raise ValueError(f"issue base must be an absolute HTTPS URL: {base!r}")
    return base


def resolve_issue_url(
    issue: str,
    issue_map: dict[str, str],
    issue_base: str,
    project_url: str,
) -> str | None:
    if issue in issue_map:
        return issue_map[issue]
    if issue_base:
        # github.com hosts issues at /issues/N; GitLab-shaped hosts use /-/issues/N.
        shape = "/issues/" if urlparse(issue_base).netloc == "github.com" else "/-/issues/"
        return issue_base + shape + issue
    if project_url:
        return project_url.rstrip("/") + "/-/issues/" + issue
    return None


def render(text: str, project_url: str, issue_map: dict[str, str], issue_base: str = "") -> str:
    output: list[str] = []
    offset = 0
    for match in ISSUE_RE.finditer(text):
        output.append(html.escape(text[offset : match.start()], quote=True))
        issue = match.group(1)
        url = resolve_issue_url(issue, issue_map, issue_base, project_url)
        if url is None:
            output.append(f"#{html.escape(issue, quote=True)}")
        else:
            output.append(f'<a href="{html.escape(url, quote=True)}">#{issue}</a>')
        offset = match.end()
    output.append(html.escape(text[offset:], quote=True))
    return "".join(output)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--project-url", default=os.environ.get("CI_PROJECT_URL", ""))
    parser.add_argument("--issue-links", default=os.environ.get("MAGISK_TELEGRAM_ISSUE_LINKS", ""))
    parser.add_argument("--issue-base", default="")
    args = parser.parse_args()
    if args.project_url and not args.project_url.startswith("https://"):
        parser.error("CI_PROJECT_URL must be an HTTPS URL")
    try:
        issue_map = parse_issue_map(args.issue_links)
        base_raw = args.issue_base or default_issue_base()
        issue_base = normalize_base(base_raw) if base_raw else ""
    except ValueError as exc:
        parser.error(str(exc))
    if not issue_base and not args.project_url:
        parser.error("no issue base and no CI_PROJECT_URL: issue references cannot be resolved")
    sys.stdout.write(render(sys.stdin.read(), args.project_url, issue_map, issue_base))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
