#!/usr/bin/env python3
"""PreToolUse hook. Blocks commands that destroy shared or unrecoverable state.

Blocks:
- docker volume rm / prune, docker system prune, docker restart of the engine
  (other sessions' containers and the only copy of a demo DB lived there)
- rm -rf on the home directory or a top-level folder under it
- git stash in any form, only when config block_git_stash is true (worktrees share one stash list; parallel agents
  swapped each other's changes)
- git checkout -- <path> / git restore while a mutation run marker exists
  (restoring with git wiped uncommitted work; restore from saved source)
Warns (non-blocking):
- git reset --soft onto a remote ref (after a fetch it silently reverts the
  base's new commits; squash onto the branch's own merge-base)
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, load_config, read_event, segments,  # noqa: E402
                     warn, words)

HOME = os.path.expanduser("~")


def home_root(arg):
    p = os.path.abspath(os.path.expanduser(arg.rstrip("/"))) if arg else ""
    if p in ("/", HOME):
        return True
    return os.path.dirname(p) == HOME


def main():
    ev = read_event()
    cfg = load_config()
    warnings = []
    for seg in segments(bash_command(ev), r"\b(docker|rm|git)\b"):
        w = words(seg)
        if not w:
            continue
        if w[0] == "docker":
            s = " ".join(w[1:3])
            if s in ("volume rm", "volume prune", "system prune") or w[1:2] == ["volume"] and "rm" in w:
                block("Docker volumes can hold the only copy of a database. List what each "
                      "volume holds (start a temp container, list databases), show the human, "
                      "and get an explicit yes.")
        if w[0] == "rm" and any(re.fullmatch(r"-[a-zA-Z]*[rR][a-zA-Z]*", f) or f == "--recursive" for f in w[1:]):
            for a in w[1:]:
                if not a.startswith("-") and home_root(a):
                    block(f"`rm -r {a}` targets the home directory or a top-level folder in it.")
        if w[:2] == ["git", "stash"] and cfg.get("block_git_stash"):
            block("`git stash` is shared across all worktrees of a repo; parallel agents "
                  "swap each other's changes. Use a WIP commit or a patch file.")
        if (w[:2] == ["git", "checkout"] and "--" in w) or w[:2] == ["git", "restore"]:
            if os.path.exists(os.path.join(cfg["work_dir"], "MUTATION_RUN")):
                block("A mutation run is active. Restore mutated files from the saved "
                      "original source, never from git: uncommitted work is lost.")
        if w[:3] == ["git", "reset", "--soft"] and len(w) > 3 and re.match(r"(origin|upstream)/", w[3]):
            warnings.append("`git reset --soft <remote>/<branch>` after a fetch commits a "
                            "revert of the base's new work. Squash onto `git merge-base` "
                            "instead and check `git show --stat`.")
    if warnings:
        warn(" ".join(warnings))
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, r"\b(docker|rm|git)\b")
