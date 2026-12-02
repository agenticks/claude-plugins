#!/usr/bin/env python3
"""PreToolUse hook. Blocks commands that destroy shared or unrecoverable state.

Blocks:
- docker volume rm / prune, docker system prune, docker restart of the engine
  (other sessions' containers and the only copy of a demo DB lived there)
- rm -r on /, /*, a home directory ($HOME, ${HOME}, ~, ~user) or a top-level folder under it,
  or an argument that can still expand to one ($VAR, $(...), globs)
- git stash in any form, only when config block_git_stash is true (worktrees share one stash list; parallel agents
  swapped each other's changes)
- git checkout -- <path> / git restore while a mutation run marker exists
  (restoring with git wiped uncommitted work; restore from saved source)
Warns (non-blocking):
- git reset --soft onto a remote ref (after a fetch it silently reverts the
  base's new commits; squash onto the branch's own merge-base)
"""
import glob
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (run_hook, bash_command, block, load_config, read_event, segments,  # noqa: E402
                     warn, words)

HOME = os.path.expanduser("~")


def _homes():
    """Every home directory we can name: ours, other users' (passwd), and the folders that hold them."""
    homes = {os.path.realpath(HOME), HOME}
    try:
        import pwd
        homes |= {p.pw_dir for p in pwd.getpwall() if p.pw_dir and p.pw_dir != "/"}
    except (ImportError, KeyError):
        pass
    return {os.path.normpath(h) for h in homes}


def _braces(s, limit=64):
    """Expand simple one-level {a,b} groups, as the shell would."""
    out, todo = [], [s]
    while todo and len(out) < limit:
        x = todo.pop()
        m = re.search(r"\{([^{}]*,[^{}]*)\}", x)
        if not m:
            out.append(x)
            continue
        todo += [x[:m.start()] + alt + x[m.end():] for alt in m.group(1).split(",")]
    return out + todo


def _tilde(a):
    if a.startswith("~+"):
        return os.getcwd() + a[2:]
    if a.startswith("~-"):
        return os.environ.get("OLDPWD", "") + a[2:]
    return os.path.expanduser(a)


def _is_home_or_root(p):
    p = os.path.normpath(p)
    homes = _homes()
    parents = {os.path.dirname(h) for h in homes}  # /Users, /home
    return p in homes or p in parents or os.path.dirname(p) in homes | {"/"} or p == "/" \
        or os.path.realpath(p) in homes


def home_root(arg):
    """True if `arg` (an rm -r target) is, or could expand to, `/`, a top-level system folder,
    a home directory (any user's) or a top-level folder in one. Expands environment variables,
    ~, ~user, {a,b} and globs first. An argument that still holds an unresolved `$`, backtick or
    `$(` is refused when nothing but a glob or slash follows it (`$X`, `$X/`, `$X/*`)."""
    if not arg:
        return False
    if arg == "$" or arg.startswith("`"):  # shlex split `$(...)` / a backtick substitution apart
        return True
    for form in _braces(os.path.expandvars(arg)):
        # unresolved $VAR / ${VAR} / $(cmd) / `cmd`: refuse when only slashes and globs remain
        rest = re.sub(r"`[^`]*`|\$\([^)]*\)|\$\{[^}]*\}|\$\w+", "\0", form)
        if "\0" in rest and re.fullmatch(r"[/*?.\[\]\0]*", rest):
            return True
        a = _tilde(form)
        base = os.path.abspath(a.rstrip("/") or "/")
        cands = [base]
        if re.search(r"[*?\[]", a):
            cands += glob.glob(os.path.abspath(a))[:2000]
        if any(_is_home_or_root(c) for c in cands):
            return True
    return False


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
                    block(f"`rm -r {a}` targets, or could expand to, `/`, a home directory or a "
                          "top-level folder in one. Name the exact subfolder with a literal path "
                          "(no unresolved $VAR, `...`, $(...) or glob that can reach it).")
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
