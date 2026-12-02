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
import _common  # noqa: E402
from _common import run_hook, bash_command, block, read_event, segments, words  # noqa: E402

SECRET_FILES = re.compile(r"(^|/)(\.env(\.[\w-]+)?|\.netrc|\.npmrc|\.pypirc|credentials(\.json)?|"
                          r"id_rsa|id_ed25519|\.git-credentials)$")
GATE = (r"\b(env|printenv|export|declare|typeset|compgen|set|heroku|kubectl|cat|less|more|head|tail|grep|rg|awk|sed)\b"
        r"|config-vars|\.env|netrc|npmrc|pypirc|credentials|id_rsa|id_ed25519")
READERS = {"cat", "less", "more", "head", "tail", "bat", "strings", "xxd", "od", "grep", "rg",
           "awk", "sed"}


def _names(args):
    """Arguments that are not options (variable names / assignments / commands)."""
    return [a for a in args if not a.startswith("-") or a == "-"]


def env_dump(w):
    """Reason string if the command prints the whole environment (or all variables), else None.
    A wrapped `env VAR=x cmd` never reaches here: parse_commands strips `env` and runs the
    check on `cmd`. What is left as `env` has no command to run, so it prints."""
    prog, args = w[0], w[1:]
    if prog == "env":
        # `env` reaches here only without a command of its own (`env VAR=x cmd` is stripped to
        # `cmd`). It then prints the inherited environment unless -i / - clears it first.
        # Values of -u / -C are skipped, so `env -u -i` does not count as clearing; a combined
        # short-option cluster (-iv, -ui, -Ci) is never trusted to clear (the letters after u/C/S
        # are that option's value).
        if any(a in ("--help", "--version") for a in args):
            return None
        clears, i = False, 0
        while i < len(args):
            a = args[i]
            if a in ("-u", "-C", "--unset", "--chdir"):
                i += 2
                continue
            if a in ("-i", "--ignore-environment", "-"):  # clusters (-iv, -ui) never count
                clears = True
            i += 1
        if clears:
            return None
        return "`env` without a command prints every variable, secrets included."
    if prog == "printenv":
        if _names(args) or any(a in ("--help", "--version") for a in args):
            return None  # printenv NAME ...
        return "`printenv` without variable names prints every variable, secrets included."
    if prog in ("export", "declare", "typeset"):
        if not _names(args):
            return (f"`{prog}` with no variable names (`{prog} -p`, `-x`, `-px`, ...) prints every "
                    "variable, secrets included. Name the variable: `declare -p NAME`.")
        return None
    if prog == "compgen":
        letters = "".join(a[1:] for a in args if a.startswith("-") and not a.startswith("--"))
        kinds = [args[i + 1] for i, a in enumerate(args[:-1]) if a == "-A"]
        if re.search(r"[ve]", letters.replace("A", "")) or {"variable", "export", "setopt"} & set(kinds):
            return "`compgen -v/-e/-A variable` lists every variable name in the environment."
        return None
    if prog == "set" and not args:
        return "`set` with no arguments prints every variable, secrets included."
    return None


def check(seg, full):
    w = words(seg)
    if not w:
        return None
    why = env_dump(w)
    if why:
        return why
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
    segs = segments(full, GATE)
    if _common.PARSE_FLAGS["env_split"]:
        block("`env -S` / `--split-string` hands env a command string that is not parsed here, so "
              "it can hide an environment dump. Use plain `env VAR=x cmd ...` instead.")
    for seg in segs:
        why = check(seg, full)
        if why:
            block(why)
    sys.exit(0)


if __name__ == "__main__":
    run_hook(main, GATE)
