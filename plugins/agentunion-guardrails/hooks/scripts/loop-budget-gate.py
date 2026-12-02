#!/usr/bin/env python3
"""PreToolUse hook. Enforces a retry budget per workflow step.

Counts attempts on the tools that make up a retry loop: every `Agent` call,
and Bash commands matching the configured test/run commands
(`budget_commands`, default: the test_command). The orchestrator writes the
budget from the workflow's retry limit:

    .factory/<ticket>/budget.json
    {"step": "build", "max_attempts": 3, "attempts": 0}

Each counted call increments `attempts` in the most recently modified
budget.json. Once attempts exceed max_attempts the call is blocked with
"retry budget spent: escalate to the human". No budget.json, no limit.

Failure it prevents: unbounded loops (fix, run, fail, fix again) that spend
paid runs and hours without ever telling the human the approach is failing.
The orchestrator resets `attempts` when it moves to the next step.
"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import run_hook, bash_command, block, load_config, read_event, segments  # noqa: E402


def counted(ev, cfg):
    if ev.get("tool_name") in ("Agent", "Task"):
        return True
    cmds = cfg.get("budget_commands") or ([cfg["test_command"]] if cfg.get("test_command") else [])
    return any(c and seg.startswith(c) for seg in segments(bash_command(ev)) for c in cmds)


def main():
    ev = read_event()
    cfg = load_config()
    if not counted(ev, cfg):
        sys.exit(0)
    files = sorted(glob.glob(os.path.join(cfg["work_dir"], "*", "budget.json")),
                   key=os.path.getmtime, reverse=True)
    if not files:
        sys.exit(0)
    path = files[0]
    try:
        b = json.load(open(path))
    except (OSError, json.JSONDecodeError):
        block(f"{path} is unreadable. The orchestrator must rewrite it before more attempts.")
    b["attempts"] = int(b.get("attempts", 0)) + 1
    with open(path, "w") as fh:
        json.dump(b, fh)
    mx = int(b.get("max_attempts", 3))
    if b["attempts"] > mx:
        block(f"Retry budget spent for step '{b.get('step', '?')}' ({mx} attempts). Stop and "
              "escalate to the human: what was tried, what failed each time, the options.")
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, None)
