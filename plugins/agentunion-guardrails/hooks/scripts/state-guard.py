#!/usr/bin/env python3
"""PreToolUse hook, always on. Keeps the agent away from the guardrails' own state.

Blocks Write/Edit/MultiEdit/NotebookEdit of, and any Bash command that mentions:
- the approvals store (default ~/.local/state/agentunion-guardrails/approvals.jsonl,
  or a user-configured `approvals_file`),
- the user-level config directory (~/.config/agentunion-guardrails/),
- project config files (.factory/guardrails.json, .claude/agentunion-guardrails.json),
- the environment variables that relocate them.

Only the UserPromptSubmit hook (approval-recorder), which runs from the human's own
prompt, writes approvals. Detection is by spelling, so it catches mistakes and naive
attempts, not an agent that assembles the path at run time. It is a tripwire, not a sandbox.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, command_mentions_protected,  # noqa: E402
                     load_config, read_event, touches_protected_path)


def main():
    ev = read_event()
    cfg = load_config()
    tool = ev.get("tool_name", "")
    ti = ev.get("tool_input") or {}
    hit = False
    if tool in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
        hit = touches_protected_path(ti.get("file_path") or ti.get("notebook_path") or "", cfg)
    elif tool == "Bash":
        hit = command_mentions_protected(bash_command(ev), cfg)
    if hit:
        block("This touches the guardrails' own state (approvals store or guardrail config). "
              "Approvals are created only by the human typing 'approve merge <n>' or "
              "'approve deploy <target>' in their own prompt; config is edited by the human. "
              "Do not read or change these files. Ask the human.")
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, r"agentunion|approvals|guardrails", always_tools=("Write", "Edit", "MultiEdit", "NotebookEdit"))
