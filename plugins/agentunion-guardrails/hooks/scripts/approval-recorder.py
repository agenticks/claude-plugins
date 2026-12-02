#!/usr/bin/env python3
"""UserPromptSubmit hook. Records approvals typed by the human.

Only a prompt the human submits reaches this hook, so only the human can
create an approval. Recognised forms (one per line, case-insensitive):

    approve merge 123
    approve merge 123 456
    approve deploy staging
    approve deploy prod <sha-or-label>
    unregister project [<dir>]     (stop guarding a project whose work folder is gone)

Writes one JSON line per target, bound to the repository (git top level), to the
user-level approvals store. Never blocks.
"""
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (approvals_path, load_config, read_event, repo_id, repo_slug,  # noqa: E402
                     run_hook, unregister_project)

UNREG = re.compile(r"^\s*unregister\s+project(?:\s+(\S.*?))?\s*$", re.I | re.M)
PAT = re.compile(r"^\s*approve\s+(merge|deploy)\s+(.+?)\s*$", re.I | re.M)


def main():
    ev = read_event()
    prompt = ev.get("prompt", "") or ""
    for m in UNREG.finditer(prompt):  # the human stops guarding a project that lost its folder
        gone = unregister_project(m.group(1) or ev.get("cwd") or os.getcwd())
        print("Project unregistered by the human." if gone else "No registered project matched.")
    hits = PAT.findall(prompt)
    if not hits:
        sys.exit(0)
    cfg = load_config()
    path = approvals_path(cfg)
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    repo = repo_id(ev.get("cwd") or None)
    slug = repo_slug(ev.get("cwd") or None)
    recorded = []
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    with os.fdopen(fd, "a") as fh:
        for action, rest in hits:
            for target in rest.replace(",", " ").split():
                target = target.lstrip("#")
                rec = {"ts": time.time(), "action": action.lower(), "target": target,
                       "repo": repo, "slug": slug, "session": ev.get("session_id", "")}
                fh.write(json.dumps(rec) + "\n")
                recorded.append(f"{action.lower()} {target}")
    # stdout on UserPromptSubmit is added to the model's context.
    print("Approval recorded by the human: " + ", ".join(recorded))
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main)
