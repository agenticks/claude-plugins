#!/usr/bin/env python3
"""PreToolUse hook. Blocks deploy commands unless approved AND nothing is running.

Deploy commands are matched by `deploy_patterns` in the config. The target is
taken from the user-level `deploy_targets` mapping (remote/app/context token ->
environment); a command that matches no entry has target `unknown` and always needs approval.
Approval: the human typed 'approve deploy <target>' within the TTL.
Idle check: `run_state_command` must exit 0 and print nothing.

Pre-approved staging deploys (pack policy) set `deploy_preapproved` to a list
of targets, e.g. ["staging"]; the idle check still runs for them.

Failure it prevents: a deploy that restarted workers under a live user run,
and a delegated agent that checked the wrong table before deploying.
"""
import fnmatch
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (bash_command, block, find_approval, load_config,  # noqa: E402
                     read_event, regex_hits, run_argv, run_cwd, run_hook, segments, words)
import _common  # noqa: E402


TARGET_OPTS = {"-a", "--app", "-r", "--remote", "--context", "--cluster", "--project", "-n",
               "--namespace", "-e", "--env", "--environment", "--target", "--stage", "--app-name"}


# Options/variables that choose WHERE a command acts but that the gate cannot map to an
# environment. Any of them makes the target `unknown` (blocked unless approved).
UNMODELLED_OPTS = {"--kubeconfig", "--server", "--user", "--token", "--kube-context",
                   "--kube-apiserver", "--kube-as-user", "--as", "--org", "--team",
                   "--scope", "--profile", "--region", "--account", "--site", "--workspace",
                   "--api-url", "--endpoint", "--host", "--registry"}
UNMODELLED_OPTS_NOT_GIT = {"-s"}  # kubectl --server; `git push -s` is --signed
UNMODELLED_ENV = re.compile(
    r"(?<![\w-])(KUBECONFIG|KUBE_\w+|HELM_KUBE\w*|HEROKU_\w+|FLY_\w+|VERCEL_\w+|"
    r"NETLIFY_\w+|RAILWAY_\w+|RENDER_\w+|AWS_\w+|GOOGLE_APPLICATION_CREDENTIALS|"
    r"CLOUDSDK_\w+|GCLOUD_\w+|AZURE_\w+|ARM_\w+|TF_WORKSPACE|TF_VAR_\w+|TF_CLI_\w+|"
    r"GH_REPO|GIT_\w+)=")
# A git global option before the subcommand (`git -C dir push`, `git -c remote.x.url=.. push`,
# `--git-dir`, `--work-tree`) can redirect the push; the command parser drops them, so this
# looks at the raw command text.
GIT_GLOBAL_OPT = re.compile(r"(?<![\w-])git[\"']?\s+-")
# `git push` options that consume the next word (so it is not a remote or refspec).
GIT_PUSH_OPT_ARG = {"-o", "--push-option", "--repo", "--receive-pack", "--exec"}


def target_tokens(seg):
    """Words in target position: the remote of `git push`, values of --app/--context/...
    options, and bare flags the user mapped (e.g. --prod). Also reports whether a target
    selector the gate does not model was present."""
    w = words(seg)
    toks = []
    unmodelled = False
    is_push = w[:2] == ["git", "push"]
    if is_push:
        pos, repo, i = [], None, 2
        while i < len(w):
            a = w[i]
            if a in GIT_PUSH_OPT_ARG:
                if a == "--repo" and i + 1 < len(w):
                    repo = w[i + 1]
                i += 2
                continue
            if a.startswith("--repo="):
                repo = a.split("=", 1)[1]
            elif not a.startswith("-"):
                pos.append(a)
            i += 1
        toks += [repo] if repo else pos[:1]
    i = 0
    while i < len(w):
        a = w[i]
        if a in TARGET_OPTS and i + 1 < len(w):
            toks.append(w[i + 1])
            i += 2
            continue
        m = re.match(r"(--[\w-]+)=(.*)$", a)
        if m and m.group(1) in TARGET_OPTS:
            toks.append(m.group(2))
        name = m.group(1) if m else a
        if name in UNMODELLED_OPTS or (not is_push and w[:1] != ["git"]
                                       and name in UNMODELLED_OPTS_NOT_GIT):
            unmodelled = True
        if is_unmodelled_assign(a):
            unmodelled = True
        i += 1
    return toks, [a for a in w if a.startswith("-")], unmodelled


def is_unmodelled_assign(word):
    return bool(UNMODELLED_ENV.match(word))


def targets_of(seg, cfg, cmd="", git_global=False):
    """Environments from the user-level `deploy_targets` mapping (token -> environment,
    fnmatch patterns allowed). If ANY target-position token is unmapped or maps to more
    than one environment, none is found, or a target selector the gate does not model
    (--kubeconfig, --server, KUBECONFIG=, HEROKU_APP=, ...) appears in the segment or
    anywhere in the full command `cmd`, "unknown" is included; every environment named
    needs approval and "unknown" is never pre-approved."""
    mapping = cfg.get("deploy_targets") or {}
    toks, flags, unmodelled = target_tokens(seg)
    envs, unknown = set(), not toks or unmodelled or bool(UNMODELLED_ENV.search(cmd)) \
        or git_global or bool(GIT_GLOBAL_OPT.search(cmd))
    for t in toks:
        hit = {env for pat, env in mapping.items() if fnmatch.fnmatchcase(t, pat)}
        if len(hit) == 1:
            envs |= hit
        else:
            unknown = True
            envs |= hit
    for f in flags:
        envs |= {env for pat, env in mapping.items() if f == pat}
    if unknown or not envs:
        envs.add("unknown")
    return sorted(envs)


def run_state(cfg):
    argv = run_argv(cfg.get("run_state_command"))
    if not argv:
        return None, "no run_state_command configured in user-level config"
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=60,
                           cwd=run_cwd())
    except subprocess.TimeoutExpired:
        return False, "run_state_command timed out"
    except OSError as e:
        return False, f"run_state_command could not start: {e}"
    if p.returncode != 0:
        return False, f"run_state_command failed (exit {p.returncode}): {p.stderr.strip()[:200]}"
    out = p.stdout.strip()
    return (out == ""), out[:500]


def main():
    ev = read_event()
    cfg = load_config()
    cmd = bash_command(ev)
    pats = []
    for p in cfg.get("deploy_patterns", []):
        try:
            pats.append(re.compile(p))
        except re.error:
            continue
    gate = "|".join(f"(?:{p.pattern})" for p in pats) or None
    segs = segments(cmd, gate)
    git_global = _common.PARSE_FLAGS["git_global_option"]
    hits = regex_hits(pats, segs)  # time-budgeted: a runaway pattern blocks
    for idx, seg in enumerate(segs):
        if idx not in hits:
            continue
        for tgt in targets_of(seg, cfg, cmd, git_global):
            pre = tgt != "unknown" and tgt in (cfg.get("deploy_preapproved") or [])
            if not pre and not find_approval(cfg, "deploy", tgt):
                why = (" (no `deploy_targets` entry names this remote/app/context, so the "
                       "environment is unknown)") if tgt == "unknown" else ""
                block(f"Deploy to '{tgt}'{why} needs the human to type 'approve deploy {tgt}'. "
                      "State what will deploy (commit, app) and what is running, then stop.")
            idle, detail = run_state(cfg)
            if idle is None:
                block(f"Deploy to '{tgt}' blocked: {detail}. Configure `run_state_command` in "
                      "user-level config so in-flight jobs can be checked before a restart.")
            if not idle:
                block(f"Deploy to '{tgt}' blocked: jobs are in flight. Tell the human what is "
                      f"running and wait for an explicit go.\n{detail}")
    sys.exit(0)


GATE = r"\b(git|kubectl|heroku|flyctl|fly|vercel|helm|terraform|gh)\b|deploy|prod"

if __name__ == "__main__":
    run_hook(main, GATE)
