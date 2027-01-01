#!/usr/bin/env python3
"""Shared probes answering "does this issue URL exist on its host?".

Used by the release-time checker (telegram_issue_check.py) and the send-time
renderer (telegram_issue_links.py) so both share one verdict vocabulary:

- ``OK``           the host confirmed the issue exists.
- ``DEAD``         the host confirmed it is absent (GitHub 404/410, GitLab 404).
- ``UNVERIFIED``   tokens, rate limits or the network prevented a conclusion;
                   callers must never treat this as dead.

Notes on the verdicts:
- GitHub answers a request for a nonexistent issue with 404, or with 410
  "Pull requests are disabled for this repo" when the repository turned pull
  requests off; both mean the reference does not exist there.
- GitLab answers 404 for both "absent" and "present but the available token
  cannot see it". Inside a pipeline of the same (or a public) project that
  ambiguity does not bite; keep that assumption in mind before pointing
  MAGISK_TELEGRAM_ISSUE_LINKS at a private fork of another project.
"""
from __future__ import annotations

import os
import re
import subprocess
from urllib.parse import urlparse

GITHUB_TOKEN_VARS = ("GITHUB_TOKEN", "GITHUB_PAT", "GITHUB_RELEASE_TOKEN", "GH_TOKEN")


def resolve_strict_mode(flag: str, env_name: str) -> bool:
    """Resolve strictness: CLI flag > environment > auto (strict inside CI)."""
    flag = flag.strip().lower()
    if flag in ("on", "1", "true", "yes"):
        return True
    if flag in ("off", "0", "false", "no"):
        return False
    # Remaining values (auto, or anything unrecognised) fall back to the env.
    raw = os.environ.get(env_name, "").strip().lower()
    if raw in ("1", "on", "true", "yes"):
        return True
    if raw in ("0", "off", "false", "no"):
        return False
    return os.environ.get("CI", "").strip().lower() not in ("", "false", "0", "no")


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
        return "UNVERIFIED", f"#-url is not a GitHub issue URL: {url}"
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
        return "DEAD", "not found on GitHub"
    if status == "410":
        return "DEAD", "GitHub returned 410: the resource is absent (issues/PRs disabled replaces the plain 404)"
    if status == "000":
        return "UNVERIFIED", f"GitHub API unreachable (no token or network); skipped after {timeout}s"
    return "UNVERIFIED", f"GitHub API returned HTTP {status}"


def check_gitlab(url: str, timeout: int) -> tuple[str, str]:
    parsed = urlparse(url)
    match = re.fullmatch(r"/(.+)/-/issues/([0-9]+)", parsed.path)
    if not match:
        return "UNVERIFIED", f"#-url is not a GitLab issue URL: {url}"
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
        return "UNVERIFIED", f"GitLab API rejected the available token (HTTP {status})"
    if status == "404":
        return "DEAD", "not found in the GitLab project (or the available token cannot see it)"
    if status == "000":
        return "UNVERIFIED", f"GitLab API unreachable; skipped after {timeout}s"
    return "UNVERIFIED", f"GitLab API returned HTTP {status}"


def check_url(url: str, timeout: int) -> tuple[str, str]:
    host = urlparse(url).netloc
    if host == "github.com":
        return check_github(url, timeout)
    api_base = os.environ.get("CI_API_V4_URL", "").strip()
    if host == "gitlab.com" or (api_base and urlparse(api_base).netloc == host):
        return check_gitlab(url, timeout)
    return "UNVERIFIED", "unknown issue host; skipped"
