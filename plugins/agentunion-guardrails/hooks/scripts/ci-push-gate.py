#!/usr/bin/env python3
"""PreToolUse hook. Blocks `git push` of a branch whose push triggers CI.

Reads `.github/workflows/*.yml` in the current repo. If any workflow has an
`on: push` trigger whose `branches` list matches the pushed branch (or has no
branch filter at all), the push is blocked. CI on a pull request is fine.
Commit messages with [skip ci] are not inspected: put the branch under an
allowed prefix (config `ci_branch_allow_prefixes`) or push it as a PR.

Failure it prevents: throwaway and backup branch pushes that burned paid CI
minutes. Parsing is a deliberate line scan (no YAML dependency); it errs on
the side of blocking.
"""
import fnmatch
import glob
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import run_hook, bash_command, block, load_config, read_event, segments, words  # noqa: E402


def push_branches(seg):
    w = words(seg)
    if w[:2] != ["git", "push"]:
        return None
    args = [a for a in w[2:] if not a.startswith("-")]
    if "--delete" in w or "-d" in w or "--tags" in w:
        return []
    refs = args[1:] if len(args) >= 2 else []
    if not refs:
        p = subprocess.run(["git", "rev-parse", "--abbrev-ref", "HEAD"], capture_output=True, text=True)
        return [p.stdout.strip()] if p.returncode == 0 else []
    out = []
    for r in refs:
        dst = r.split(":", 1)[-1]
        out.append(dst.replace("refs/heads/", "").lstrip("+"))
    return out


def push_filters(path):
    """Return list of branch filters for `push:` triggers; [] means no filter (all)."""
    lines = [ln.rstrip("\n") for ln in open(path) if ln.strip() and not ln.lstrip().startswith("#")]
    for i, ln in enumerate(lines):
        m = re.match(r"^['\"]?on['\"]?\s*:\s*(.*)$", ln)
        if not m:
            continue
        inline = m.group(1).strip()
        if inline:  # on: push   /   on: [push, pull_request]
            return [] if re.search(r"\bpush\b", inline) else None
        # block form: find `push:` among the children of on:
        for j in range(i + 1, len(lines)):
            if not lines[j].startswith((" ", "\t")):
                return None
            pm = re.match(r"^(\s+)push\s*:\s*(.*)$", lines[j])
            if not pm:
                continue
            ind = len(pm.group(1))
            body = []
            for k in range(j + 1, len(lines)):
                if len(lines[k]) - len(lines[k].lstrip()) <= ind:
                    break
                body.append(lines[k].strip())
            text = "\n".join(body)
            bm = re.search(r"^branches\s*:\s*\[([^\]]*)\]", text, re.M)
            if bm:
                return [b.strip().strip("'\"") for b in bm.group(1).split(",") if b.strip()]
            if re.search(r"^branches\s*:\s*$", text, re.M):
                after = text.split("branches:", 1)[1].splitlines()[1:]
                out = []
                for a in after:
                    if not a.startswith("-"):
                        break
                    out.append(a[1:].strip().strip("'\""))
                return out
            if re.search(r"^(tags|branches-ignore)\s*:", text, re.M):
                return ["__tags_or_ignore__"]
            return []
        return None
    return None


def main():
    ev = read_event()
    cfg = load_config()
    wfs = glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml")
    for seg in segments(bash_command(ev), r"\bgit\b"):
        brs = push_branches(seg)
        if not brs or not wfs:
            continue
        for br in brs:
            if any(br.startswith(p) for p in cfg.get("ci_branch_allow_prefixes", [])):
                continue
            for wf in wfs:
                flt = push_filters(wf)
                if flt is None or flt == ["__tags_or_ignore__"]:
                    continue
                if flt == [] or any(fnmatch.fnmatch(br, f) for f in flt):
                    block(f"Pushing '{br}' triggers CI via {wf} (on: push). CI on a PR is "
                          "fine; a branch push is not. Open a PR, use an excluded branch "
                          "name, or ask the human.")
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, r"\bgit\b")
