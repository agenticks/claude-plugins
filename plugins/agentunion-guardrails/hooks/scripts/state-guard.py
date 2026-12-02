#!/usr/bin/env python3
"""PreToolUse hook, always on. Keeps the agent away from the guardrails' own state.

Blocks Write/Edit/MultiEdit/NotebookEdit of, and any Bash command that mentions:
- the approvals store (default ~/.local/state/agentunion-guardrails/approvals.jsonl,
  or a user-configured `approvals_file`),
- the user-level config directory (~/.config/agentunion-guardrails/),
- project config files (.factory/guardrails.json, .claude/agentunion-guardrails.json),
- the environment variables that relocate them,
- Bash commands that delete, move or rename the factory work folder (`.factory/`), which
  would switch the factory gates off (a project that once had one stays guarded anyway: the
  user-level registry in the state directory remembers it).

Only the UserPromptSubmit hook (approval-recorder), which runs from the human's own
prompt, writes approvals. Detection is by spelling, so it catches mistakes and naive
attempts, not an agent that assembles the path at run time. It is a tripwire, not a sandbox.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, command_mentions_protected,  # noqa: E402
                     command_removes_workdir, load_config, protected_workdirs,
                     read_event, segments, touches_protected_path)


def main():
    ev = read_event()
    cfg = load_config()
    tool = ev.get("tool_name", "")
    ti = ev.get("tool_input") or {}
    hit = False
    if tool in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
        path = ti.get("file_path") or ti.get("notebook_path") or ""
        hit = touches_protected_path(path, cfg)
        if not hit and path and os.path.realpath(os.path.expanduser(path)) \
                in protected_workdirs(cfg):
            block("This would replace the factory work folder with a file, which switches the "
                  "factory gates off. Ask the human.")
    elif tool == "Bash":
        cmd = bash_command(ev)
        segments(cmd)  # always-on parse: blocks `env -S` and other unparsed env options centrally
        hit = command_mentions_protected(cmd, cfg)
        if not hit and command_removes_workdir(cmd, cfg):
            block("This command would delete, move or rename the factory work folder "
                  f"(`{cfg.get('work_dir') or '.factory'}/`). The factory gates (merge, deploy, "
                  "test evidence, scope, budget) are enabled by that folder, so removing it "
                  "switches them off. Only the human does that. Ask the human; do not work "
                  "around it.")
    if hit:
        block("This touches the guardrails' own state (approvals store or guardrail config). "
              "Approvals are created only by the human typing 'approve merge <n>' or "
              "'approve deploy <target>' in their own prompt; config is edited by the human. "
              "Do not read or change these files. Ask the human.")
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, r"agentunion|approvals|guardrails|\b(rm|rmdir|unlink|trash|mv|find|git)\b", always_tools=("Write", "Edit", "MultiEdit", "NotebookEdit"))
