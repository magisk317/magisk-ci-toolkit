#!/usr/bin/env python3
"""Fail closed when test source sets are absent from selected Gradle test tasks."""
from __future__ import annotations
import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

TEST_SOURCE_DIRS = {"test", "jvmTest", "commonTest", "androidHostTest", "androidDeviceTest",
                    "jsTest", "nativeTest", "wasmJsTest", "wasmWasiTest"}
TEST_TASK_RE = re.compile(r"(test|check|pure[-_]?modules)", re.IGNORECASE)


def load_config(path: Path) -> dict:
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def changed_paths(root: Path, toolkit: Path, supplied: str | None) -> list[str]:
    if supplied:
        return Path(supplied).read_text(encoding="utf-8").splitlines()
    fd, path = tempfile.mkstemp()
    os.close(fd)
    try:
        subprocess.run(["bash", str(toolkit / "ci" / "changed_paths.sh"), path], cwd=root, check=True)
        return Path(path).read_text(encoding="utf-8").splitlines()
    finally:
        os.unlink(path)


def full_scope(paths: list[str], config: dict) -> bool:
    if not paths or paths[0] == "full":
        return True
    if os.environ.get("CI_COMMIT_TAG") or os.environ.get("GITHUB_REF_TYPE") == "tag":
        return True
    return any(any(fnmatch.fnmatchcase(path, pattern) for pattern in config["full_paths"]) for path in paths[1:])


def module_roots(root: Path) -> list[Path]:
    roots = []
    for build_file in root.rglob("build.gradle*"):
        if any(part in {"build", ".git", ".gradle"} for part in build_file.parts):
            continue
        roots.append(build_file.parent)
    return sorted(set(roots), key=lambda path: len(path.parts), reverse=True)


def test_modules(root: Path, roots: list[Path]) -> set[Path]:
    result: set[Path] = set()
    for source_dir in root.rglob("src"):
        if any(part in {"build", ".git", ".gradle"} for part in source_dir.parts):
            continue
        for name in TEST_SOURCE_DIRS:
            candidate = source_dir / name
            if candidate.is_dir() and any(candidate.rglob("*")):
                owner = next((module for module in roots if candidate.is_relative_to(module)), None)
                if owner is not None:
                    result.add(owner)
    return result


def owner(path: str, root: Path, roots: list[Path]) -> Path | None:
    candidate = (root / path).resolve()
    return next((module for module in roots if candidate == module or candidate.is_relative_to(module)), None)


def normalized(value: str) -> str:
    return re.sub(r"[^a-z0-9]", "", value.lower())


def test_tasks(tasks: set[str]) -> set[str]:
    return {task for task in tasks if TEST_TASK_RE.search(task)}


def rule_tasks_for(path: str, config: dict) -> set[str]:
    for rule in config.get("rules", []):
        if any(fnmatch.fnmatchcase(path, pattern) for pattern in rule.get("paths", [])):
            return set(rule.get("tasks", []))
    return set(config.get("full_tasks", [])) if config.get("unknown", "full") == "full" else set()


def matching_task(module: Path, root: Path, tasks: set[str]) -> str | None:
    relative = module.relative_to(root)
    components = [normalized(part) for part in relative.parts if normalized(part)]
    module_token = "".join(components)
    for task in test_tasks(tasks):
        token = normalized(task)
        if "puremodules" in token:
            return task
        if module_token and module_token in token:
            return task
        if any(len(component) >= 4 and component in token for component in components):
            return task
    return None


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--toolkit", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--tasks-file", required=True)
    parser.add_argument("--paths-file")
    parser.add_argument(
        "--exclude",
        action="append",
        default=[],
        metavar="MODULE_DIR",
        help=(
            "repository-relative module directory to exempt from the mapping "
            "coverage (repeatable); for checked-out gitlinks such as "
            "build-logic that are no longer Gradle modules of this build"
        ),
    )
    args = parser.parse_args()

    root = Path(args.root).resolve()
    toolkit = Path(args.toolkit).resolve()
    config = load_config(Path(args.config))
    paths = changed_paths(root, toolkit, args.paths_file)
    selected = {line.strip() for line in Path(args.tasks_file).read_text(encoding="utf-8").splitlines() if line.strip()}
    roots = module_roots(root)
    modules = test_modules(root, roots)
    excluded = {e.strip().rstrip("/") for e in args.exclude if e.strip()}
    if excluded:
        roots = [r for r in roots if str(r.relative_to(root)) not in excluded]
        modules = {m for m in modules if str(m.relative_to(root)) not in excluded}
    failures: list[str] = []
    full = full_scope(paths, config)

    if full:
        required = modules
    else:
        required = set()
        for path in paths[1:]:
            if not path:
                continue
            module = owner(path, root, roots)
            if module is None or module not in modules:
                continue
            rule_tasks = test_tasks(rule_tasks_for(path, config))
            if rule_tasks.intersection(test_tasks(selected)):
                continue
            if matching_task(module, root, selected) is None:
                failures.append(f"{path}: module {module.relative_to(root)} has test sources but selected tasks contain no matching test task")

    if full:
        for module in sorted(required, key=str):
            if matching_task(module, root, selected) is None:
                failures.append(f"full scope: module {module.relative_to(root)} has test sources but full_tasks contain no matching test task")

    if failures:
        print("\n".join(f"test-task mapping error: {failure}" for failure in failures), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
