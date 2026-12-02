"""Shared helpers for factory guardrail hooks. Stdlib only.

Hook contract (Claude Code): JSON on stdin. Exit 0 allows. Exit 2 blocks and
stderr is shown to the model. Anything else is a non-blocking error.
"""
import glob
import json
import math
import os
import re
import select
import shlex
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))

DEFAULTS = {
    "approvals_file": "",  # empty = <state dir>/approvals.jsonl (user level, outside any project)
    "approval_ttl_hours": 4,
    "work_dir": ".factory",
    "test_command": "",
    "run_state_command": "",
    "source_globs": ["src/", "app/", "lib/", "server/", "client/", "packages/"],
    "deploy_patterns": [
        r"\bgit\s+push\s+\S*(heroku|deploy|prod)\S*",
        r"\bheroku\s+(releases:rollback|ps:restart|container:release)\b",
        r"\bflyctl\s+deploy\b|\bfly\s+deploy\b",
        r"\bkubectl\s+(apply|rollout|set\s+image)\b",
        r"\bvercel\s+(--prod|deploy\s+--prod)\b",
    ],
    "ci_branch_allow_prefixes": ["wip/", "tmp/"],
    # user-level only: {"heroku-prod": "prod", "*-staging": "staging"} (token -> environment)
    "deploy_targets": {},
    # Plugin additions
    "disabled_hooks": [],
    "enable_factory_hooks": False,
    "block_git_stash": False,
}

# Hooks that only act in a project that has set up the factory work folder
# (`.factory/` in the project). Without it they allow everything.
ALWAYS_ON = {"secret-read-gate", "destructive-gate", "disk-gate", "browser-singleton",
             "state-guard"}
FACTORY_HOOKS = {"approval-recorder", "merge-gate", "deploy-gate", "test-evidence-gate",
                 "scope-gate", "loop-budget-gate", "ci-push-gate"}


# Settings that name a program to execute. They may come only from user-level
# config (outside the project), never from a file a repository can ship.
EXEC_KEYS = ("run_state_command", "browser_ps_command")

# Project config (a file the repository ships) may only TIGHTEN. Every key not
# listed here is ignored with a warning: it could loosen a gate or disable a hook.
PROJECT_UNION = ("deploy_patterns", "browser_forbidden")   # add patterns / forbidden flags
PROJECT_LITERAL = ("deploy_patterns",)  # project entries are literal text, never regexes
PROJECT_TRUE = ("enable_factory_hooks", "block_git_stash")  # may switch on, never off
PROJECT_MAX = ("disk_min_free_gb",)                         # may raise the floor
PROJECT_MIN = ("approval_ttl_hours",)                       # may shorten the TTL
PROJECT_FILL = ("test_command", "source_globs")             # only where the user set nothing
PROJECT_INTERSECT = ("ci_branch_allow_prefixes",)           # may remove allowed prefixes

_warned = set()


def literal_pattern(text):
    """A project-supplied pattern as a regex that matches the text literally (whitespace runs
    match any whitespace run). Linear time: no repetition of groups, no alternation."""
    return r"\s+".join(re.escape(x) for x in text.split())


def _warn_once(msg):
    if msg not in _warned:
        _warned.add(msg)
        sys.stderr.write("[factory guardrail: warning] " + msg + "\n")


def config_dir():
    return os.environ.get("AGENTUNION_GUARDRAILS_CONFIG_DIR") or \
        os.path.expanduser("~/.config/agentunion-guardrails")


def state_dir():
    return os.environ.get("AGENTUNION_GUARDRAILS_STATE_DIR") or \
        os.path.expanduser("~/.local/state/agentunion-guardrails")


def user_config_paths():
    return [os.path.join(config_dir(), "config.json")]


def project_config_paths():
    proj = os.environ.get("CLAUDE_PROJECT_DIR", "")
    return [os.path.join(os.getcwd(), ".factory", "guardrails.json"),
            os.path.join(proj, ".claude", "agentunion-guardrails.json") if proj else "",
            os.path.join(os.getcwd(), ".claude", "agentunion-guardrails.json")]


def _read_json(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
        if not isinstance(data, dict):
            raise ValueError("top level is not an object")
        return data
    except (OSError, ValueError) as e:
        _warn_once(f"ignoring unreadable config {path}: {e}")
        return {}


def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def _strs(v):
    return isinstance(v, list) and all(isinstance(x, str) for x in v)


def _apply_project(cfg, proj, path):
    for k, v in proj.items():
        try:
            if k in EXEC_KEYS:
                _warn_once(f"ignoring `{k}` in project config {path}: commands are accepted only "
                           "from user-level config (~/.config/agentunion-guardrails/config.json).")
            elif k in PROJECT_UNION and _strs(v):
                if k in PROJECT_LITERAL:  # a repository must not ship a regex (ReDoS)
                    v = [literal_pattern(x) for x in v if x.strip()]
                cfg[k] = list(cfg.get(k) or []) + [x for x in v if x not in (cfg.get(k) or [])]
            elif k in PROJECT_TRUE and v is True:
                cfg[k] = True
            elif k in PROJECT_MAX and _num(v):
                cfg[k] = max(float(cfg.get(k, 0) or 0), float(v))
            elif k in PROJECT_MIN and _num(v):
                cfg[k] = min(float(cfg[k]), float(v))
            elif k in PROJECT_FILL and not cfg.get(k) and (isinstance(v, str) or _strs(v)):
                cfg[k] = v
            elif k in PROJECT_INTERSECT and _strs(v):
                cfg[k] = [x for x in cfg.get(k, []) if x in v]
            else:
                _warn_once(f"ignoring `{k}` in project config {path}: not a valid tightening "
                           "(see README, Threat model). Put loosening settings in user-level config.")
        except (OverflowError, TypeError, ValueError, KeyError) as e:
            _warn_once(f"ignoring `{k}` in project config {path}: {e}")


def load_config():
    cfg = dict(DEFAULTS)
    for c in user_config_paths():
        if c and os.path.isfile(c):
            cfg.update(_read_json(c))
            break
    for c in project_config_paths():
        if c and os.path.isfile(c):
            trial = dict(cfg)
            try:
                _apply_project(trial, _read_json(c), c)
                cfg = trial
            except Exception as e:  # a bad project file is dropped, never fatal
                _warn_once(f"dropping project config {c}: {e}")
            break
    return cfg


def run_argv(value):
    """Turn a configured command (list, or a string split like a shell would) into an
    absolute-path argv. Never run through a shell. argv[0] must be absolute after
    expanding ~, or a bare program name found on the user's PATH (absolute entries
    only); anything that would resolve against the repository is rejected."""
    if isinstance(value, str):
        try:
            value = shlex.split(value)
        except ValueError:
            value = []
    argv = [str(x) for x in value] if isinstance(value, list) else []
    if not argv:
        return []
    prog = os.path.expanduser(argv[0])
    if not os.path.isabs(prog):
        if os.sep in prog:
            _warn_once(f"ignoring command {argv[0]!r}: a relative path would resolve inside the "
                       "repository. Use an absolute path such as ~/bin/run-state.sh.")
            return []
        path = os.pathsep.join(d for d in os.environ.get("PATH", "").split(os.pathsep)
                               if os.path.isabs(d))
        prog = shutil.which(prog, path=path) or ""
        if not prog:
            _warn_once(f"ignoring command {argv[0]!r}: not found on PATH.")
            return []
    return [prog] + argv[1:]


def run_cwd():
    """Configured commands run from the user's home, never from the repository."""
    return os.path.expanduser("~")


_EVENT = {}


def read_event():
    raw = sys.stdin.read()
    try:
        ev = json.loads(raw) if raw.strip() else {}
    except json.JSONDecodeError:
        ev = {}
    _EVENT.update(ev if isinstance(ev, dict) else {})
    return dict(_EVENT)


def run_hook(main, gate=None, always_tools=()):
    """Run a hook's main(). An unexpected exception fails CLOSED (exit 2) when the tool call
    is one this hook gates (a Bash command matching `gate`, or a tool in `always_tools`),
    and allows everything else."""
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:
        cmd = bash_command(_EVENT)
        gated = _EVENT.get("tool_name") in always_tools or bool(gate and cmd and re.search(gate, cmd))
        sys.stderr.write(f"[factory guardrail{'' if gated else ': warning'}] internal error in "
                         f"{_hook_name()}: {type(e).__name__}: {e}. "
                         + ("Blocking this guarded action; fix the hook or config." if gated
                            else "Allowing: this call is not one the hook guards.") + "\n")
        sys.exit(2 if gated else 0)


def bash_command(ev):
    if ev.get("tool_name") != "Bash":
        return ""
    return (ev.get("tool_input") or {}).get("command", "") or ""


_WRAPPERS = {"env", "sudo", "doas", "command", "nohup", "time", "xargs", "nice", "exec",
             "builtin", "stdbuf", "timeout", "setsid", "ionice", "chronic"}
_SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
_INTERP = re.compile(r"^(python[0-9.]*|perl|node|nodejs|ruby|php|lua|deno|bun)$")
_SHELL_OPT_ARG = {"-o", "-O", "+o", "+O", "--rcfile", "--init-file"}
_OPT_ARG = {"sudo": {"-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U", "-r", "-t"},
            "doas": {"-u", "-C"},
            "xargs": {"-I", "-n", "-P", "-d", "-L", "-E", "-s", "-a", "-J"},
            "nice": {"-n"}, "timeout": {"-s", "-k"},
            "ionice": {"-c", "-n", "-p"}, "stdbuf": {"-i", "-o", "-e"}}
_GIT_OPT_ARG = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix"}
_PUNCT = ";&|()<>\n"
_HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
_ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


def _strip_heredocs(text):
    """-> (text without heredoc bodies, [bodies in order of their << operators])."""
    out, bodies, pending, cur = [], [], [], None
    for line in text.split("\n"):
        if cur is not None:
            if line.strip() == cur[0]:
                bodies.append("\n".join(cur[1]))
                cur = pending.pop(0) if pending else None
                if cur is not None:
                    cur = (cur, [])
            else:
                cur[1].append(line)
            continue
        out.append(line)
        delims = [m.group(2) for m in _HEREDOC.finditer(line.replace("<<<", "   "))]
        if delims:
            cur = (delims[0], [])
            pending = delims[1:]
    if cur is not None:  # unterminated: the rest is the body
        bodies.append("\n".join(cur[1]))
    return "\n".join(out), bodies


def _tokenize(text):
    lex = shlex.shlex(text, posix=True, punctuation_chars=_PUNCT)
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    return list(lex)


def _subshells(text):
    """Bodies of $(...) and `...` that the shell would run (not inside single quotes)."""
    out, i, n, sq, dq = [], 0, len(text), False, False
    while i < n:
        c = text[i]
        if c == "\\" and not sq:
            i += 2
            continue
        if c == "'" and not dq:
            sq = not sq
        elif c == '"' and not sq:
            dq = not dq
        elif not sq and text.startswith("$(", i):
            depth, j = 1, i + 2
            while j < n and depth:
                depth += (text[j] == "(") - (text[j] == ")")
                j += 1
            out.append(text[i + 2:j - 1] if depth == 0 else text[i + 2:])
            i = j
            continue
        elif not sq and c == "`":
            j = text.find("`", i + 1)
            out.append(text[i + 1:j if j > 0 else n])
            i = (j if j > 0 else n) + 1
            continue
        i += 1
    return out


# Set while parsing: lets a gate ask "did a git global option precede a subcommand?" after
# calling segments(). Reset at the start of every segments() call.
PARSE_FLAGS = {"git_global_option": False, "env_split": False}


def _note_git_env(assignment):
    """GIT_DIR=, GIT_CONFIG_*=, GIT_WORK_TREE= ... redirect git like a global option."""
    if assignment.startswith("GIT_"):
        PARSE_FLAGS["git_global_option"] = True


def _unwrap(argv, extra, stdin_ok=None):
    """Strip env assignments and wrapper programs; return normalised argv.
    Strings that a shell or eval would run are appended to `extra`."""
    stdin_ok = stdin_ok if stdin_ok is not None else [True]
    for _ in range(12):
        i = 0
        while i < len(argv) and _ASSIGN.match(argv[i]):
            _note_git_env(argv[i])
            i += 1
        argv = argv[i:]
        if not argv:
            return argv
        head = os.path.basename(argv[0])
        if head not in _WRAPPERS:
            break
        rest = argv[1:]
        if head == "command" and rest and rest[0] in ("-v", "-V"):
            break
        j = 0
        if head == "env":
            # Allowlist only, by design: env's option grammar (clusters, abbreviations, BSD and
            # GNU extras, -S strings) is not modelled. Any other option token blocks centrally.
            while j < len(rest):
                a = rest[j]
                if a in ("-i", "--ignore-environment", "-", "-0", "--null"):
                    j += 1
                elif a in ("-u", "--unset") and j + 1 < len(rest):
                    j += 2
                elif a.startswith("--unset=") and len(a) > 8:
                    j += 1
                elif a == "--":
                    j += 1
                    break
                elif a in ("--help", "--version") and len(rest) == 1:
                    j += 1
                elif a.startswith("-"):
                    PARSE_FLAGS["env_split"] = True
                    j += 1
                else:
                    break
        else:
            while j < len(rest) and rest[j].startswith("-") and rest[j] != "-":
                j += 2 if rest[j] in _OPT_ARG.get(head, ()) else 1
        rest = rest[j:]
        if head == "timeout" and rest:
            rest = rest[1:]
        while head == "env" and rest and _ASSIGN.match(rest[0]):
            _note_git_env(rest[0])
            rest = rest[1:]
        if not rest:
            break
        argv = rest
    head = os.path.basename(argv[0])
    argv = [head] + argv[1:]
    if head == "git":
        k = 1
        while k < len(argv) and argv[k].startswith("-"):
            k += 2 if argv[k] in _GIT_OPT_ARG else 1
        if k > 1:
            PARSE_FLAGS["git_global_option"] = True
        argv = ["git"] + argv[k:]
    elif head == "gh":
        k = 1
        repos = []  # keep every selector: merge-gate blocks when they disagree
        while k < len(argv) and argv[k].startswith("-"):
            a = argv[k]
            if a in ("-R", "--repo") and k + 1 < len(argv):
                repos.append(argv[k + 1])
                k += 2
            elif a.startswith("--repo="):
                repos.append(a.split("=", 1)[1])
                k += 1
            elif a.startswith("-R") and len(a) > 2:
                repos.append(a[2:])
                k += 1
            elif a == "--hostname":  # takes a value, which is not the subcommand
                k += 2
            else:
                k += 1
        argv = ["gh"] + argv[k:] + [x for r in repos for x in ("--repo", r)]
    if head in _SHELLS:
        k = 1
        while k < len(argv):
            a = argv[k]
            if a in _SHELL_OPT_ARG:
                k += 2
                continue
            if a.startswith("-") and not a.startswith("--") and "c" in a:
                if k + 1 < len(argv):
                    extra.append(argv[k + 1])
                    stdin_ok[0] = False
                break
            if not a.startswith(("-", "+")):
                stdin_ok[0] = False  # runs a script file
                break
            k += 1
    elif head == "eval":
        extra.append(" ".join(argv[1:]))
    return argv


def parse_commands(cmd, depth=0):
    """-> (list of normalised argv lists, ok). Splits on ; & && || | newline ( ),
    follows $(...), backticks, `bash -c`, eval; strips env assignments and wrappers;
    text fed to a shell or interpreter on stdin (heredoc, here-string, pipe from
    echo/printf/cat) is parsed as commands too.
    ok is False when the line cannot be parsed (unbalanced quotes, too deep)."""
    if depth > 6:
        return [], False
    cmd, bodies = _strip_heredocs(cmd)
    try:
        toks = _tokenize(cmd)
    except ValueError:
        return [], False
    out, extra, cur, ok = [], [], [], True
    st = {"skip": False, "stdin": "", "pipe": False, "prev_text": ""}

    def flush():
        nonlocal cur
        if cur:
            ok_stdin = [True]
            a = _unwrap(cur, extra, ok_stdin)
            if a:
                head = a[0]
                consumer = head in _SHELLS or _INTERP.match(head)
                if consumer and ok_stdin[0]:
                    if st["stdin"]:
                        extra.append(st["stdin"])
                        if head not in _SHELLS:  # interpreter source: also check its string literals
                            extra.extend(m.group(2) for m in re.finditer(
                                r"""(["'])((?:(?!\1).)+)\1""", st["stdin"]))
                    if st["pipe"] and st["prev_text"]:
                        extra.append(st["prev_text"])
                if head == "gh" and st["stdin"]:
                    a = a + ["--stdin-body", st["stdin"]]
                out.append(a)
                st["prev_text"] = st["stdin"] or (" ".join(a[1:]) if head in ("echo", "printf") else "")
            else:
                st["prev_text"] = ""
        else:
            st["prev_text"] = ""
        cur = []
        st["stdin"] = ""
        st["pipe"] = False

    want = None
    for t in toks:
        if t and all(ch in _PUNCT for ch in t):
            sep_pipe = t == "|"
            if t in ("<<", "<<<"):
                want = t
                continue
            flush()
            st["pipe"] = sep_pipe
            st["skip"] = ("<" in t or ">" in t) and not any(ch in t for ch in ";&|()\n")
            continue
        if want == "<<":
            want = None
            st["stdin"] += (bodies.pop(0) if bodies else "") + "\n"
            continue
        if want == "<<<":
            want = None
            st["stdin"] += t + "\n"
            continue
        if st["skip"]:
            st["skip"] = False
            continue
        cur.append(t)
    flush()
    for inner in _subshells(cmd) + extra:
        sub, sub_ok = parse_commands(inner, depth + 1)
        out.extend(sub)
        ok = ok and sub_ok
    return out, ok


def _coarse_split(cmd):
    return [s.strip() for s in re.split(r"&&|\|\||;|\||\n|&", cmd) if s.strip()]


def regex_budget():
    try:
        return max(0.1, float(os.environ.get("AGENTUNION_GUARDRAILS_REGEX_BUDGET", "5")))
    except ValueError:
        return 5.0


def regex_hits(patterns, texts, flags=0):
    """-> set of indexes of `texts` that any of `patterns` (compiled regexes or strings) matches.
    Evaluated in a forked child with a time budget: a pattern that does not finish in time
    (catastrophic backtracking) BLOCKS the call (exit 2) instead of letting the hook's outer
    timeout expire, which Claude Code treats as allow. Falls back to in-process matching
    where fork is unavailable."""
    pats = [re.compile(p, flags) if isinstance(p, str) else p for p in patterns]
    if not pats or not texts:
        return set()

    def run():
        return {i for i, t in enumerate(texts) if any(p.search(t) for p in pats)}

    if not hasattr(os, "fork"):
        return run()
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:  # child
        try:
            os.close(r)
            os.write(w, json.dumps(sorted(run())).encode())
            os._exit(0)
        except BaseException:
            os._exit(3)
    os.close(w)
    deadline, buf, done = time.time() + regex_budget(), b"", False
    try:
        while True:
            left = deadline - time.time()
            if left <= 0:
                break
            if not select.select([r], [], [], left)[0]:
                break
            chunk = os.read(r, 65536)
            if not chunk:
                done = True
                break
            buf += chunk
    finally:
        os.close(r)
        if not done:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        _, status = os.waitpid(pid, 0)
    if not done or status != 0:
        block("Pattern evaluation did not finish within the time budget (a catastrophic regex "
              "in `deploy_patterns`, `disk_heavy_patterns` or a hook gate?). Blocking this call "
              "instead of letting the hook time out. Fix the pattern in user-level config.")
    return set(json.loads(buf.decode() or "[]"))


def segments(cmd, gate=None):
    """Simple commands of a shell line, each as a string `words()` splits back exactly.
    If the line cannot be parsed and mentions something `gate` (a regex) looks for,
    block: a gate must not be bypassed by a quoting trick."""
    PARSE_FLAGS["git_global_option"] = False
    PARSE_FLAGS["env_split"] = False
    cmds, ok = parse_commands(cmd)
    if PARSE_FLAGS["env_split"]:
        # Central fail-closed for every gate: an `env` option we do not parse (-S string, an
        # unknown or ambiguous long option) could hide any command from every gate.
        block("This `env` command uses an option the guardrails do not model (anything but -i, "
              "--ignore-environment, -, -0, --null, -u NAME, --unset NAME, --unset=NAME, --). "
              "Options such as -S, -C, -a, -P, -L, -U, clusters and abbreviations can hide a "
              "command from every gate. Use plain `env VAR=x cmd ...` instead.")
    if not ok and re.search(r"(^|[^\w-])env($|[^\w-])", cmd):
        # tokenizing failed, so the env allowlist never ran: fail closed
        block("This command line could not be parsed (unbalanced quotes) and it uses `env`, "
              "whose options the guardrails cannot check. Rewrite it as plain commands, using "
              "`env VAR=x cmd ...` without options other than -i and -u NAME.")
    if not ok:
        if gate and regex_hits([gate], [cmd]):
            block("This command line could not be parsed safely (unbalanced quotes or "
                  "nesting too deep) and it mentions something this hook guards. Rewrite it "
                  "as plain commands.")
        return _coarse_split(cmd) + [shlex.join(c) for c in cmds]
    return [shlex.join(c) for c in cmds]


def words(seg):
    try:
        return shlex.split(seg)
    except ValueError:
        return seg.split()


def block(reason):
    sys.stderr.write("[factory guardrail] " + reason.strip() + missing_note() + "\n")
    sys.exit(2)


def warn(reason):
    # Non-blocking: stdout on exit 0 is not shown to the model for PreToolUse,
    # so warnings go to stderr with exit 1 (shown to the user, not blocking).
    sys.stderr.write("[factory guardrail: warning] " + reason.strip() + "\n")
    sys.exit(1)


def approvals_path(cfg):
    p = cfg.get("approvals_file") or os.path.join(state_dir(), "approvals.jsonl")
    return os.path.expanduser(p)


def repo_id(cwd=None):
    """Identity of the repository an approval belongs to: the git top-level directory."""
    cwd = cwd or os.getcwd()
    try:
        p = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=cwd,
                           capture_output=True, text=True, timeout=10)
        top = p.stdout.strip() if p.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        top = ""
    return os.path.realpath(top or cwd)


def repo_slug(cwd=None):
    """owner/repo of the `origin` remote (any host), lower case; '' when there is no remote."""
    try:
        p = subprocess.run(["git", "remote", "get-url", "origin"], cwd=cwd or os.getcwd(),
                           capture_output=True, text=True, timeout=10)
        url = p.stdout.strip() if p.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        url = ""
    m = re.search(r"([^/:\s]+)/([^/\s]+?)(?:\.git)?/*$", url)
    return f"{m.group(1)}/{m.group(2)}".lower() if m else ""


def find_approval(cfg, action, target, slug=None):
    """True if the human typed 'approve <action> <target>' for THIS checkout and for the
    GitHub owner/repo being acted on (`slug`, default this checkout's origin) within the TTL."""
    path = approvals_path(cfg)
    if not os.path.isfile(path):
        return False
    horizon = time.time() - float(cfg["approval_ttl_hours"]) * 3600
    here = repo_id()
    want = (repo_slug() if slug is None else slug).lower()
    with open(path) as fh:
        for line in fh:
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            if rec.get("action") == action and str(rec.get("target")) == str(target) \
                    and rec.get("repo") == here and rec.get("slug", "") == want \
                    and rec.get("ts", 0) >= horizon:
                return True
    return False


# Paths only the human (or the UserPromptSubmit recorder) may write. Detected by
# spelling in the command text, which stops accidents and naive attempts, not an
# agent that builds the path at run time (see README, Threat model).
_PROTECTED_NAMES = ("approvals.jsonl", "projects.json", "unregister_project", "agentunion-guardrails.json", "FACTORY_GUARDRAILS_CONFIG",
                    "AGENTUNION_GUARDRAILS_CONFIG_DIR", "AGENTUNION_GUARDRAILS_STATE_DIR")


def protected_dirs(cfg=None):
    dirs = [os.path.expanduser(d) for d in (state_dir(), config_dir())]
    return dirs + [r for r in (os.path.realpath(d) for d in dirs) if r not in dirs]


def touches_protected_path(path, cfg=None):
    fp = os.path.realpath(os.path.expanduser(path or ""))
    base = os.path.basename(fp)
    if base in ("approvals.jsonl", "projects.json", "agentunion-guardrails.json"):
        return True
    if fp.endswith(os.sep + os.path.join(".factory", "guardrails.json")):
        return True
    if cfg and fp == os.path.realpath(approvals_path(cfg)):
        return True
    return any(fp == d or fp.startswith(d + os.sep) for d in protected_dirs(cfg))


def command_mentions_protected(cmd, cfg=None):
    deq = re.sub(r"""['"\\]""", "", cmd)
    for text in (cmd, deq):
        if any(n in text for n in _PROTECTED_NAMES):
            return True
        if re.search(r"\.factory/guardrails\.json", text):
            return True
        if any(d in text for d in protected_dirs(cfg)):
            return True
        if cfg and approvals_path(cfg) in text:
            return True
        if "unregister" in text and re.search(r"_common|agentunion|guardrails", text):
            return True
        if "agentunion-guardrails" in text and re.search(r"\.local|\.config|XDG_|/state\b|\bstate/", text):
            return True
    return False


def protected_workdirs(cfg):
    """Existing work folders (absolute paths) that deleting or moving would switch the factory
    gates off: those of the cwd, CLAUDE_PROJECT_DIR and registered ancestors of the cwd."""
    wd = work_dir_name(cfg)
    if os.path.isabs(wd):
        return [os.path.normpath(wd)] if os.path.exists(wd) else []
    reg = _registry()["projects"]
    out = []
    for d in project_dirs():
        real = os.path.realpath(d)
        for base in [d, real] + [r for r in reg if real.startswith(r.rstrip(os.sep) + os.sep)]:
            p = os.path.normpath(os.path.join(base, wd))
            if os.path.exists(p) and p not in out:
                out.append(p)
    return out + [os.path.realpath(p) for p in out if os.path.realpath(p) not in out]


def _arg_forms(arg):
    a = os.path.expanduser(os.path.expandvars(arg))
    forms = [os.path.normpath(os.path.abspath(a))]
    if re.search(r"[*?\[]", a):
        forms += [os.path.normpath(os.path.abspath(m)) for m in glob.glob(a)[:200]]
    return forms + [os.path.realpath(f) for f in forms]


def _names_workdir(arg, prots, ancestors):
    names = {os.path.basename(p) for p in prots}
    for f in _arg_forms(arg):
        if f in prots or os.path.basename(f) in names:
            return True
        if ancestors and any(p.startswith(f.rstrip(os.sep) + os.sep) for p in prots):
            return True
    return False


def command_removes_workdir(cmd, cfg):
    """True if a shell command would delete, move or rename the factory work folder (rm, rmdir,
    unlink, trash, mv, find -delete/-exec rm, git clean -d on an untracked folder). By spelling,
    like the other state checks: a tripwire for accidents and naive attempts."""
    prots = protected_workdirs(cfg)
    if not prots:
        return False
    for seg in segments(cmd):  # no gate: an unparseable line falls back to a coarse split
        w = words(seg)
        if not w:
            continue
        prog, args = w[0], w[1:]
        flags = [a for a in args if a.startswith("-") and a != "--"]
        pos = [a for a in args if not a.startswith("-") or a == "-"]
        if prog in ("rm", "rmdir", "unlink", "trash", "trash-put", "gio"):
            rec = any(re.fullmatch(r"-[a-zA-Z]*[rR][a-zA-Z]*", f) or f == "--recursive" for f in flags)
            if any(_names_workdir(a, prots, rec) for a in pos):
                return True
        elif prog == "mv":
            srcs = pos if any(f in ("-t", "--target-directory") or f.startswith("--target-directory=")
                              for f in flags) else pos[:-1]
            if any(_names_workdir(a, prots, False) for a in srcs):
                return True
        elif prog == "find":
            if any(x in args for x in ("-delete", "-exec", "-execdir", "-ok", "-okdir")) \
                    and (any(_names_workdir(a, prots, False) for a in pos) or any(
                        os.path.basename(p) in " ".join(args) for p in prots)):
                if "-delete" in args or re.search(r"-(exec|execdir|ok|okdir)\s+\S*(rm|rmdir|mv|trash)\b", seg):
                    return True
        elif prog == "git" and args[:1] == ["clean"]:
            cl = "".join(f.lstrip("-") for f in flags if not f.startswith("--"))
            if "d" in cl and "n" not in cl and "--dry-run" not in flags:
                for p in prots:
                    tracked = subprocess.run(["git", "ls-files", "--", p], capture_output=True,
                                             text=True, cwd=os.path.dirname(p)).stdout.strip()
                    if not tracked:
                        return True
    return False


def _hook_name():
    return os.path.splitext(os.path.basename(sys.argv[0]))[0]


def registry_path():
    return os.path.join(state_dir(), "projects.json")


def _registry():
    try:
        with open(registry_path()) as fh:
            d = json.load(fh)
        return d if isinstance(d, dict) and isinstance(d.get("projects"), dict) else {"projects": {}}
    except (OSError, ValueError):
        return {"projects": {}}


def _save_registry(reg):
    path = registry_path()
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(reg, fh, indent=1, sort_keys=True)
    os.replace(tmp, path)


def project_dirs():
    return [d for d in (os.getcwd(), os.environ.get("CLAUDE_PROJECT_DIR", "")) if d]


def work_dir_name(cfg):
    return cfg.get("work_dir") or ".factory"


def registered_projects():
    return sorted(_registry()["projects"])


def active_projects(cfg):
    """-> (projects whose work folder exists, registered projects whose folder is gone) for the
    current cwd / CLAUDE_PROJECT_DIR. A registered project directory that is an ancestor of the
    cwd counts too, so `cd src` does not switch the gates off. Registers new projects in the
    user-level registry (outside the project: the agent cannot edit it, state-guard blocks it)."""
    wd, reg = work_dir_name(cfg), _registry()["projects"]
    present, missing, seen = [], [], set()
    for d in project_dirs():
        real = os.path.realpath(d)
        cands = [real] + [r for r in reg if r != real and real.startswith(r.rstrip(os.sep) + os.sep)]
        for c in cands:
            if c in seen:
                continue
            seen.add(c)
            if os.path.isdir(os.path.join(c, wd)):
                present.append(c)
            elif c in reg:
                missing.append(c)
    new = [p for p in present if p not in reg]
    if new:
        try:
            r = _registry()
            for p in new:
                r["projects"][p] = {"work_dir": wd, "first_seen": int(time.time())}
            _save_registry(r)
        except OSError as e:
            _warn_once(f"could not record project in {registry_path()}: {e}")
    return present, missing


MISSING = []  # registered projects whose work folder is gone (set by _skip_reason)


def missing_note():
    if not MISSING:
        return ""
    return (f" NOTE: the work folder of registered project {', '.join(MISSING)} is missing, so the "
            "factory gates stay ON (fail closed). Do not try to restore, recreate or work "
            "around it. Tell the human; only the human can change this.")


def unregister_project(path):
    """Forget a project (human-only: called from approval-recorder on a prompt the human typed).
    Removes the exact project, or the registered ancestor of `path`. -> the removed path or None."""
    real = os.path.realpath(os.path.expanduser(path))
    reg = _registry()
    for cand in [real] + [r for r in reg["projects"] if real.startswith(r.rstrip(os.sep) + os.sep)]:
        if reg["projects"].pop(cand, None) is not None:
            _save_registry(reg)
            return cand
    return None


def _skip_reason(name):
    """Why this hook should allow everything, or '' if it should run."""
    off = {x.strip() for x in os.environ.get("AGENTUNION_GUARDRAILS_DISABLE", "").split(",")}
    try:
        cfg = load_config()
    except Exception:
        cfg = dict(DEFAULTS)  # unreadable config must never block the user
    if name in off or name in (cfg.get("disabled_hooks") or []):
        return "disabled"
    if name in FACTORY_HOOKS and not cfg.get("enable_factory_hooks"):
        try:
            present, missing = active_projects(cfg)
        except Exception:
            present, missing = [], []
        MISSING.extend(missing if not present else [])
        if not present and not missing:
            return "no factory work folder"
    return ""


# Runs when a hook script imports this module: allow silently if the hook is
# switched off or needs a work folder the project does not have.
if _hook_name() in FACTORY_HOOKS | ALWAYS_ON:
    if _skip_reason(_hook_name()):
        sys.stdin.read()
        sys.exit(0)
