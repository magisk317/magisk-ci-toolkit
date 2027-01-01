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

With ``--verify`` every resolved URL is probed on its host (see issue_probe):
a reference the host confirms DEAD is downgraded to plain text — a confirmed
dead link is never emitted as a hyperlink — and reported on stderr as
``ISSUE-LINK-DEAD``; an unverifiable URL (network, token, rate limit) keeps
its link and reports ``ISSUE-LINK-UNVERIFIED``. In strict mode (``--strict
on``, or auto inside CI; env override MAGISK_TELEGRAM_ISSUE_STRICT=0|1) any
dead reference exits 2 after the output has been written, so the release
announcer fails closed and sends nothing until the reference is fixed.
"""
from __future__ import annotations

import argparse
import html
import os
import re
import sys
from urllib.parse import urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from issue_probe import check_url, resolve_strict_mode  # noqa: E402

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


def render(
    text: str,
    project_url: str,
    issue_map: dict[str, str],
    issue_base: str = "",
    probe=None,
) -> tuple[str, list[str]]:
    """Render text to Telegram HTML.

    Returns (html, dead_tokens). ``probe(url) -> (verdict, detail)`` is called
    once per unique resolved URL when given; a DEAD verdict downgrades that
    token to plain text and records it in dead_tokens (warnings are the
    caller's job so both call sites can phrase them consistently).
    """
    output: list[str] = []
    offset = 0
    dead: list[str] = []
    verdict_cache: dict[str, tuple[str, str]] = {}
    for match in ISSUE_RE.finditer(text):
        output.append(html.escape(text[offset : match.start()], quote=True))
        issue = match.group(1)
        url = resolve_issue_url(issue, issue_map, issue_base, project_url)
        if url is None:
            output.append(f"#{html.escape(issue, quote=True)}")
        elif probe is not None:
            if url not in verdict_cache:
                verdict_cache[url] = probe(url)
            verdict, _detail = verdict_cache[url]
            if verdict == "DEAD":
                dead.append(f"#{issue} -> {url}")
                output.append(f"#{html.escape(issue, quote=True)}")
            else:
                output.append(f'<a href="{html.escape(url, quote=True)}">#{issue}</a>')
        else:
            output.append(f'<a href="{html.escape(url, quote=True)}">#{issue}</a>')
        offset = match.end()
    output.append(html.escape(text[offset:], quote=True))
    return "".join(output), dead


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--project-url", default=os.environ.get("CI_PROJECT_URL", ""))
    parser.add_argument("--issue-links", default=os.environ.get("MAGISK_TELEGRAM_ISSUE_LINKS", ""))
    parser.add_argument("--issue-base", default="")
    parser.add_argument("--verify", action="store_true",
                        help="probe resolved URLs; confirmed-dead references are "
                             "downgraded to plain text and reported on stderr")
    parser.add_argument("--strict",
                        choices=("auto", "on", "off", "1", "0", "true", "false", "yes", "no"),
                        default="auto",
                        help="with --verify: exit 2 when any reference is confirmed "
                             "dead (auto = strict inside CI; env: "
                             "MAGISK_TELEGRAM_ISSUE_STRICT=0|1)")
    parser.add_argument("--timeout", type=int, default=8)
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

    strict = resolve_strict_mode(args.strict, "MAGISK_TELEGRAM_ISSUE_STRICT")

    def probe(url: str) -> tuple[str, str]:
        verdict, detail = check_url(url, args.timeout)
        if verdict == "DEAD":
            print(f"ISSUE-LINK-DEAD {url}: {detail}", file=sys.stderr)
        elif verdict == "UNVERIFIED":
            print(f"ISSUE-LINK-UNVERIFIED {url}: {detail}", file=sys.stderr)
        return verdict, detail

    rendered, dead = render(
        sys.stdin.read(),
        args.project_url,
        issue_map,
        issue_base,
        probe=probe if args.verify else None,
    )
    sys.stdout.write(rendered)
    if args.verify and strict and dead:
        print(
            f"ISSUE-LINK-STRICT: {len(dead)} confirmed-dead issue reference(s): "
            + ", ".join(dead),
            file=sys.stderr,
        )
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
