#!/usr/bin/env python3
"""PreToolUse hook. Refuses a browser launch that would duplicate a live one.

Blocks:
- a browser binary launched with --user-data-dir=<dir> while a process with the
  same dir is already running (a setup script rerun ten times left ten windows
  on the owner's screen)
- a launch with a flag listed in config `browser_forbidden` (for example
  "headless" when the owner forbids headless evidence)
Warns (non-blocking):
- a browser binary launched with no --user-data-dir (it joins or starts the
  owner's default profile; use the pack's `browser.launch_command`)

Live processes come from config `browser_ps_command` (default `ps -axo args`),
accepted only from user-level config, run as an argv list (no shell), never taken from a tool input.
Kill a leaked browser only by exact profile dir:  pkill -f -- "--user-data-dir=<dir>"
"""
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, load_config, read_event, run_argv, run_cwd, segments,  # noqa: E402
                     warn, words)

BROWSER = re.compile(r"(chrome|chromium|brave|msedge|firefox|vivaldi|opera)", re.I)
PROFILE = re.compile(r"--user-data-dir(?:=|\s+)(\"[^\"]+\"|'[^']+'|\S+)")


def profile_of(text):
    m = PROFILE.search(text)
    return os.path.normpath(os.path.expanduser(m.group(1).strip("\"'"))) if m else ""


def profile_of_words(w):
    for i, a in enumerate(w):
        if a.startswith("--user-data-dir="):
            return os.path.normpath(os.path.expanduser(a.split("=", 1)[1]))
        if a == "--user-data-dir" and i + 1 < len(w):
            return os.path.normpath(os.path.expanduser(w[i + 1]))
    return ""


def is_launch(w):
    """True for `<browser-binary> ...`, `open -a/-na <Browser> --args ...`; false for kill, ps, grep."""
    if not w:
        return False
    head = os.path.basename(w[0])
    if head == "open":
        return any(BROWSER.search(a) for a in w[1:]) and "--args" in w
    if head in ("sh", "bash", "zsh", "pkill", "kill", "ps", "grep", "rg", "cat", "echo", "tail", "head"):
        return False
    return bool(BROWSER.search(head))


def live_profiles(cfg):
    argv = run_argv(cfg.get("browser_ps_command")) or ["ps", "-axo", "args"]
    try:
        out = subprocess.run(argv, capture_output=True, text=True, timeout=10,
                             cwd=run_cwd()).stdout
    except (OSError, subprocess.SubprocessError):
        return set()
    return {profile_of(l) for l in out.splitlines() if BROWSER.search(l) and "--user-data-dir" in l} - {""}


def main():
    ev = read_event()
    cfg = load_config()
    forbidden = [f.lstrip("-").lower() for f in cfg.get("browser_forbidden", [])]
    warnings = []
    for seg in segments(bash_command(ev), BROWSER.pattern + r"|\bopen\b"):
        w = words(seg)
        if not is_launch(w):
            continue
        for f in forbidden:
            if re.search(rf"--{re.escape(f)}\b", seg, re.I):
                block(f"`--{f}` is forbidden for browser launches by the pack (`browser.forbidden`). "
                      "Use the pack's `browser.launch_command`.")
        prof = profile_of_words(w)
        if not prof:
            warnings.append("Browser launched with no --user-data-dir. Use the pack's "
                            "`browser.launch_command` so the profile is isolated and killable.")
        elif prof in live_profiles(cfg):
            block(f"A browser with profile dir {prof} is already running. Reuse it, or clean it "
                  f"up first by exact dir: pkill -f -- \"--user-data-dir={prof}\". Do not rerun a "
                  "setup that launches a browser in a loop.")
    if warnings:
        warn(" ".join(warnings))
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, BROWSER.pattern + r"|\bopen\b")
