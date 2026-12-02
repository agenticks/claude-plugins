#!/usr/bin/env python3
"""PreToolUse hook. Refuses heavy commands when free disk space is low.

Heavy commands (config `disk_heavy_patterns`): cargo build/test/check/clippy/run/bench,
npm/pnpm/yarn install or ci, docker build, and browser launches. Free space is read on
/System/Volumes/Data (macOS data volume, when it exists) and on the current directory's
volume; the smaller value counts. Below `disk_min_free_gb` (default 5) the command is blocked.

Failure it prevents: three builders and a reviewer each made their own build target dir,
plus leaked browser profiles; the disk reached 100 percent and builds and state-file writes
failed with "no space left on device".
"""
import os
import re
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, load_config, read_event,  # noqa: E402
                     regex_hits, segments)

HEAVY = [
    r"^(\S*/)?cargo\s+(build|test|check|clippy|run|bench|install)\b",
    r"^(\S*/)?(npm|pnpm|yarn)\s+(install|i|ci|add)\b",
    r"^(\S*/)?docker\s+(build|buildx|compose\s+build)\b",
    r"(chrome|chromium|brave|msedge|firefox)\S*\s.*--user-data-dir",
]


def free_gb(paths):
    vals = []
    for p in paths:
        if os.path.isdir(p):
            vals.append(shutil.disk_usage(p).free / 1e9)
    return min(vals) if vals else None


def main():
    ev = read_event()
    cfg = load_config()
    pats = cfg.get("disk_heavy_patterns") or HEAVY
    segs = segments(bash_command(ev), r"cargo|npm|pnpm|yarn|docker|chrom|brave|msedge|firefox")
    compiled = []
    for p in pats:
        try:
            compiled.append(re.compile(p, re.I))
        except (re.error, TypeError):
            continue
    heavy = [segs[i] for i in sorted(regex_hits(compiled, segs))]
    if not heavy:
        sys.exit(0)
    floor = float(cfg.get("disk_min_free_gb", 5))
    free = free_gb(["/System/Volumes/Data", os.getcwd()])
    if free is not None and free < floor:
        block(f"Only {free:.1f} GB free, under the {floor:g} GB floor. Free space before `{heavy[0][:60]}`: "
              "delete scratch build dirs (target/, node_modules/ of finished scratch copies), "
              "leaked browser profile dirs (kill by exact dir first), review copies and mutation "
              "caches. Keep one shared build-target dir per product. Check with `df -h .`. "
              "Do not prune Docker volumes; ask the human.")
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, r"cargo|npm|pnpm|yarn|docker|chrom|brave|msedge|firefox")
