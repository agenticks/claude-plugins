#!/usr/bin/env python3
"""PreToolUse hook. Blocks commands that dump configuration or secrets.

Allowed: reading named keys, e.g. `heroku config:get FOO BAR`, or a script
that prints an explicit tuple of key names. Blocked: whole-config dumps and
prefix/blocklist filters, which leaked a database URL with its password twice
in the sessions this factory was built from.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import run_hook, bash_command, block, read_event, segments, words  # noqa: E402

SECRET_FILES = re.compile(r"(^|/)(\.env(\.[\w-]+)?|\.netrc|\.npmrc|\.pypirc|credentials(\.json)?|"
                          r"id_rsa|id_ed25519|\.git-credentials)$")
GATE = (r"\b(env|printenv|export|set|heroku|kubectl|cat|less|more|head|tail|grep|rg|awk|sed)\b"
        r"|config-vars|\.env|netrc|npmrc|pypirc|credentials|id_rsa|id_ed25519")
READERS = {"cat", "less", "more", "head", "tail", "bat", "strings", "xxd", "od", "grep", "rg",
           "awk", "sed"}


def check(seg, full):
    w = words(seg)
    if not w:
        return None
    if w[0] in ("env", "printenv", "export", "set") and len(w) == 1:
        return f"`{w[0]}` with no arguments prints every variable, secrets included."
    if w[0] == "printenv" and len(w) > 1:
        return None
    if w[0] == "heroku" and len(w) > 1 and w[1] in ("config", "config:get"):
        if w[1] == "config":
            return "`heroku config` dumps every var. Use `heroku config:get KEY1 KEY2`."
        return None
    if re.search(r"/config-vars\b", seg) and not re.search(r"for k in \(|\[['\"][A-Z0-9_]+['\"]\]", full):
        return ("config-vars API read without an explicit key allowlist. Print named keys "
                "only, e.g. `for k in ('KEY_A','KEY_B')`. Prefix or blocklist filters leak.")
    if w[0] in ("kubectl",) and "secret" in seg and ("-o" in w or "describe" in w):
        return "Reading Kubernetes secrets prints their values."
    if w[0] in READERS:
        for arg in w[1:]:
            if SECRET_FILES.search(arg):
                return f"`{w[0]} {arg}` prints a credentials file. Read one named key with a parser instead."
    return None


def main():
    ev = read_event()
    full = bash_command(ev)
    for seg in segments(full, GATE):
        why = check(seg, full)
        if why:
            block(why)
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, GATE)
