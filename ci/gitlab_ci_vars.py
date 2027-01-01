#!/usr/bin/env python3
"""Print selected scalars from a GitLab CI file's top-level ``variables:``.

The release guard needs the consumer's issue-link declarations on hosts that
never materialise GitLab's variable injection -- the GitHub Actions release
leg runs the same guard script with an empty environment. Reading the
top-level block out of the checked-out .gitlab-ci.yml gives those
declarations a second delivery path without asking every repository to
duplicate them into another language.

Scope is deliberately narrow: only the ``variables:`` block that starts at
column zero (the one GitLab itself injects globally) is parsed, entries must
be two-space ``KEY: value`` scalars, and block scalars are skipped. The
values that matter here (issue bases, ``N=url`` pin maps) are single-line
strings. Inline comments after a value are captured verbatim, so keep
comments on their own lines the way the fleet style already does. No PyYAML
on purpose: the guard's runner images ship a bare python3.

Output: one ``KEY=value`` line per requested key that carries a non-empty
value, in the order requested. A missing key is not an error; only an
unreadable file exits 2.
"""

import argparse
import sys


def top_level_variables(path):
    with open(path, "r", encoding="utf-8") as handle:
        lines = handle.read().splitlines()
    variables = {}
    in_block = False
    for raw in lines:
        line = raw.rstrip()
        stripped = line.strip()
        if not in_block:
            in_block = line == "variables:"
            continue
        if not stripped or stripped.startswith("#"):
            continue
        if not line[:1] in (" ", "\t"):
            # Back at column zero: the global variables block is over. This
            # is also what keeps job-level shadows out of the result.
            break
        if ":" not in stripped:
            continue
        key, _, value = stripped.partition(":")
        key = key.strip()
        value = value.strip()
        if not key or key[0] in "\"'":
            continue
        if value[:1] in ("|", ">"):
            # Block scalars are out of scope by design (see module docstring).
            continue
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        variables.setdefault(key, value)
    return variables


def main():
    parser = argparse.ArgumentParser(
        description="Read scalars from a GitLab CI file's top-level variables block."
    )
    parser.add_argument("--file", required=True, help="path to .gitlab-ci.yml")
    parser.add_argument("--key", action="append", required=True, dest="keys",
                        help="variable name to read (repeatable)")
    args = parser.parse_args()
    try:
        variables = top_level_variables(args.file)
    except OSError as exc:
        print(f"ERROR: cannot read {args.file}: {exc}", file=sys.stderr)
        return 2
    for key in args.keys:
        value = variables.get(key, "")
        if value:
            print(f"{key}={value}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
