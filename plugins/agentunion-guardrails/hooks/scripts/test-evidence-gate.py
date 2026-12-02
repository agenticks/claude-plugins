#!/usr/bin/env python3
"""PreToolUse hook. Blocks `git commit` without fresh test evidence.

Evidence: `.factory/<ticket>/test-evidence.json` (any ticket folder), shaped

    {"command": "<pack test command>", "exit_code": 0,
     "tree": "<git write-tree output when the suite ran>",
     "passed": 412, "failed": 0, "baseline_failures": [...], "ran_at": "<iso>"}

Rules:
- the file exists and records exit_code 0 (or failures that all appear in
  baseline_failures, i.e. failures already present on the base),
- `command` equals the configured test_command when one is configured,
- `tree` equals the tree of what is staged now (`git write-tree`), so any
  edit after the run invalidates it.

Failure it prevents: "tests pass" claimed from a run that predates the last
edit, or from a different command than the suite.
Bypass for docs-only commits: every staged path is under docs/ or ends .md.
"""
import glob
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, load_config, read_event,  # noqa: E402
                     segments, words)


def is_commit(seg):
    w = words(seg)
    return len(w) >= 2 and w[0] == "git" and "commit" in w[1:3]


def git(*args):
    p = subprocess.run(["git", *args], capture_output=True, text=True)
    return p.returncode, p.stdout.strip()


def main():
    ev = read_event()
    cfg = load_config()
    cmd = bash_command(ev)
    if not any(is_commit(s) for s in segments(cmd, r"\bgit\b")):
        sys.exit(0)
    rc, staged = git("diff", "--cached", "--name-only")
    paths = [p for p in staged.splitlines() if p]
    if paths and all(p.startswith("docs/") or p.endswith(".md") for p in paths):
        sys.exit(0)
    files = sorted(glob.glob(os.path.join(cfg["work_dir"], "*", "test-evidence.json")),
                   key=os.path.getmtime, reverse=True)
    if not files:
        block("No test evidence. Run the suite and record it in "
              ".factory/<ticket>/test-evidence.json (see guardrails/README.md) before committing.")
    rc, tree = git("write-tree")
    for f in files:
        try:
            ev_ = json.load(open(f))
        except (OSError, json.JSONDecodeError):
            continue
        want = cfg.get("test_command") or ""
        if want and ev_.get("command") != want:
            continue
        if ev_.get("tree") != tree:
            continue
        failed = set(ev_.get("failures", []))
        base = set(ev_.get("baseline_failures", []))
        if ev_.get("exit_code") == 0 or (failed and failed <= base):
            sys.exit(0)
        block(f"{f} records failures not present on the base: "
              f"{sorted(failed - base)[:10]}. Fix them or prove they fail on the base too.")
    block("Test evidence is stale: no test-evidence.json matches the staged tree "
          f"({tree[:12]}) and the configured test command. Re-run the suite after your last edit.")


if __name__ == "__main__":
    run_hook(main, r"\bgit\b")
