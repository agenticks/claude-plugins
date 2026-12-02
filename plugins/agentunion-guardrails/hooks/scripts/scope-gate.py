#!/usr/bin/env python3
"""PreToolUse hook. Blocks `gh pr create` until the scope check passed.

Needs, in the most recently modified `.factory/<ticket>/`:
- scope-check.md whose first non-empty line is `RESULT: PASS`
- found-not-done.md (may say "none", but must exist: it proves the question
  "what did I find and not do?" was asked)
- scope-check.md newer than the newest commit on the branch, so a check run
  before the last change does not count.

Failure it prevents: PRs that drifted into discovered work, or cut agreed
scope, reaching a reviewer before anyone compared them with the ask.
"""
import glob
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, load_config, read_event,  # noqa: E402
                     segments, words)


def is_pr_create(seg):
    w = words(seg)
    return w[:3] == ["gh", "pr", "create"]


def head_commit_time():
    p = subprocess.run(["git", "log", "-1", "--format=%ct"], capture_output=True, text=True)
    try:
        return int(p.stdout.strip())
    except ValueError:
        return 0


def main():
    ev = read_event()
    cfg = load_config()
    if not any(is_pr_create(s) for s in segments(bash_command(ev), r"\bgh\b")):
        sys.exit(0)
    dirs = sorted(glob.glob(os.path.join(cfg["work_dir"], "*", "")), key=os.path.getmtime,
                  reverse=True)
    if not dirs:
        block("No .factory/<ticket>/ folder. Run the scope-guardian before raising the PR.")
    d = dirs[0]
    sc = os.path.join(d, "scope-check.md")
    fnd = os.path.join(d, "found-not-done.md")
    if not os.path.isfile(sc):
        block(f"{sc} missing. Run the scope-guardian: every AC mapped to evidence, every "
              "diff hunk mapped to an AC.")
    first = next((ln.strip() for ln in open(sc) if ln.strip()), "")
    if first.upper() != "RESULT: PASS":
        block(f"{sc} says '{first}'. Resolve the scope findings or route them to "
              "found-not-done.md, then re-run the check.")
    if not os.path.isfile(fnd):
        block(f"{fnd} missing. Write it, even if it only says 'none'.")
    if os.path.getmtime(sc) < head_commit_time():
        block(f"{sc} predates the last commit. Re-run the scope check on the final diff.")
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, r"\bgh\b")
