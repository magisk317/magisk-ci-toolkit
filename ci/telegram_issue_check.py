#!/usr/bin/env python3
"""Warning-only existence check for issue references in a release section.

The Telegram release notes link bare ``#N`` tokens through the renderer's
resolution ladder (explicit map > issue base > CI project URL). This tool
re-runs that ladder for the tag's changelog section and, when the network
allows it, verifies each resolved URL actually exists on its host. It always
exits 0: a dead or unresolvable link is reported as WARN, never as a release
blocker — the guard calls this purely for visibility.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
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

GITHUB_TOKEN_VARS = ("GITHUB_TOKEN", "GITHUB_PAT", "GITHUB_RELEASE_TOKEN", "GH_TOKEN")


def extract_section(text: str, tag: str) -> str | None:
    header = re.compile(r"^## \[" + re.escape(tag) + r"\]", re.MULTILINE)
    match = header.search(text)
    if not match:
        return None
    rest = text[match.end() :]
    nxt = re.search(r"^## \[", rest, re.MULTILINE)
    return rest[: nxt.start()] if nxt else rest


def github_api_token() -> str:
    for name in GITHUB_TOKEN_VARS:
        value = os.environ.get(name, "").strip()
        if value:
            return value
    return ""


def gitlab_auth_headers() -> list[str]:
    token = os.environ.get("GITLAB_TOKEN", "").strip()
    if token:
        return ["--header", f"PRIVATE-TOKEN: {token}"]
    job_token = os.environ.get("CI_JOB_TOKEN", "").strip()
    if job_token:
        return ["--header", f"JOB-TOKEN: {job_token}"]
    return []


def curl_status(url: str, headers: list[str], timeout: int) -> str:
    try:
        result = subprocess.run(
            ["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", str(timeout), *headers, url],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=timeout + 5,
        )
    except (OSError, subprocess.SubprocessError):
        return "000"
    return result.stdout.strip() or "000"


def check_github(url: str, timeout: int) -> tuple[str, str]:
    parsed = urlparse(url)
    match = re.fullmatch(r"/([^/]+)/([^/]+?)(?:\.git)?/issues/([0-9]+)", parsed.path)
    if not match:
        return "WARN", f"#-url is not a GitHub issue URL: {url}"
    owner, repo, issue = match.groups()
    api = f"https://api.github.com/repos/{owner}/{repo}/issues/{issue}"
    headers = ["--header", "Accept: application/vnd.github+json"]
    token = github_api_token()
    if token:
        headers += ["--header", f"Authorization: Bearer {token}"]
    status = curl_status(api, headers, timeout)
    if status.startswith("2"):
        return "OK", ""
    if status == "404":
        return "WARN", "not found on GitHub"
    if status == "410":
        return "WARN", "GitHub returned 410 (issues/PRs disabled); existence unverifiable"
    if status == "000":
        return "WARN", f"GitHub API unreachable (no token or network); skipped after {timeout}s"
    return "WARN", f"GitHub API returned HTTP {status}"


def check_gitlab(url: str, timeout: int) -> tuple[str, str]:
    parsed = urlparse(url)
    match = re.fullmatch(r"/(.+)/-/issues/([0-9]+)", parsed.path)
    if not match:
        return "WARN", f"#-url is not a GitLab issue URL: {url}"
    project_path, issue = match.groups()
    api_base = os.environ.get("CI_API_V4_URL", "").strip()
    if not api_base or urlparse(api_base).netloc != parsed.netloc:
        api_base = f"{parsed.scheme}://{parsed.netloc}/api/v4"
    encoded = project_path.replace("/", "%2F")
    api = f"{api_base}/projects/{encoded}/issues/{issue}"
    status = curl_status(api, gitlab_auth_headers(), timeout)
    if status.startswith("2"):
        return "OK", ""
    if status in ("401", "403"):
        return "WARN", f"GitLab API rejected the available token (HTTP {status})"
    if status == "404":
        return "WARN", "not found in the GitLab project (or token cannot see it)"
    if status == "000":
        return "WARN", f"GitLab API unreachable; skipped after {timeout}s"
    return "WARN", f"GitLab API returned HTTP {status}"


def check_url(url: str, timeout: int) -> tuple[str, str]:
    host = urlparse(url).netloc
    if host == "github.com":
        return check_github(url, timeout)
    api_base = os.environ.get("CI_API_V4_URL", "").strip()
    if host == "gitlab.com" or (api_base and urlparse(api_base).netloc == host):
        return check_gitlab(url, timeout)
    return "WARN", "unknown issue host; skipped"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--changelog", required=True)
    parser.add_argument("--tag", required=True, help="changelog section tag, e.g. v1.1.5")
    parser.add_argument("--project-url", default=os.environ.get("CI_PROJECT_URL", ""))
    parser.add_argument("--issue-links", default=os.environ.get("MAGISK_TELEGRAM_ISSUE_LINKS", ""))
    parser.add_argument("--issue-base", default="")
    parser.add_argument("--timeout", type=int, default=8)
    parser.add_argument("--max-checks", type=int, default=40)
    args = parser.parse_args()

    try:
        issue_map = parse_issue_map(args.issue_links)
        base_raw = args.issue_base or default_issue_base()
        issue_base = normalize_base(base_raw) if base_raw else ""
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

        ok = warns = skips = 0
        capped = tokens[: args.max_checks]
        for issue in capped:
            url = resolve_issue_url(issue, issue_map, issue_base, args.project_url)
            if url is None:
                warns += 1
                print(f"WARN: #{issue} has no issue base, mapping or CI_PROJECT_URL to resolve against")
                continue
            verdict, detail = check_url(url, args.timeout)
            if verdict == "OK":
                ok += 1
                print(f"OK: #{issue} -> {url}")
            else:
                warns += 1
                print(f"WARN: #{issue} -> {url}: {detail}")
        for issue in tokens[args.max_checks :]:
            skips += 1
            print(f"WARN: #{issue} not checked (--max-checks {args.max_checks} reached)")
        print(f"Issue-link check: {ok} ok, {warns} warnings, {skips} skipped (non-blocking)")
    except Exception as exc:  # noqa: BLE001 — the check must never break a release
        print(f"WARN: issue-link check aborted: {exc}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
