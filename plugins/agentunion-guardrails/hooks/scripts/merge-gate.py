#!/usr/bin/env python3
"""PreToolUse hook. Blocks `gh pr merge N` without a fresh human approval for N.

Protection of the approvals store itself lives in state-guard.py, which is
always on. Failure it prevents: merges on "go ahead" said about a
different PR, on a green check, or on a sibling PR's approval.
"""
import os
import re
import sys
from urllib.parse import unquote

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import (bash_command, block, find_approval,  # noqa: E402
                     load_config, read_event, run_hook, segments, words)


MERGE_MUTATIONS = re.compile(r"mergePullRequest|enablePullRequestAutoMerge|mergeBranch", re.I)

# gh flags that take a value. Their value is free text and must never be read as a
# repo selector or a PR number. `-m`, `-s`, `-r`, `-d` are booleans on `gh pr merge`.
_STR_FLAGS_MERGE = {"-b", "--body", "-F", "--body-file", "-t", "--subject", "-A",
                    "--author-email", "--match-head-commit"}
_STR_FLAGS_OTHER = _STR_FLAGS_MERGE | {
    "--title", "--message", "-m", "--milestone", "-f", "--raw-field", "--field", "-H",
    "--header", "-X", "--method", "-q", "--jq", "--template", "--hostname", "--input",
    "--cache", "-p", "--preview", "-a", "--assignee", "-l", "--label", "-r", "--reviewer",
    "-B", "--base", "--head", "--json", "--comment"}
_REPO_SHAPE = re.compile(r"[\w.-]+/[\w.-]+")
BAD_SELECTOR = "<repo-selector-invalid-or-conflicting>"
NOT_INLINE = "graphql"  # approvable with 'approve merge graphql'


def _norm_repo(r):
    """-> owner/repo (lower case) or None if `r` is not a plain repo reference."""
    r = r.strip().lower()
    r = re.sub(r"^(https?://)?github\.com/", "", r)
    r = r.removesuffix(".git").rstrip("/")
    return r if _REPO_SHAPE.fullmatch(r) else None


def _scan(w, merge):
    """Walk the arguments of a gh command, skipping values of string flags.
    -> (repo selectors as written, positional words, selector problem?)"""
    strs = _STR_FLAGS_MERGE if merge else _STR_FLAGS_OTHER
    repos, pos, bad = [], [], False
    i = 1
    while i < len(w):
        x = w[i]
        if x in ("-R", "--repo"):
            if i + 1 < len(w):
                repos.append(w[i + 1])
            else:
                bad = True
            i += 2
            continue
        if x.startswith("--repo="):
            repos.append(x.split("=", 1)[1])
        elif x.startswith("-R") and not x.startswith("--") and len(x) > 2:
            repos.append(x[2:])
        elif x in strs:
            i += 2
            continue
        elif not x.startswith("-"):
            pos.append(x)
        i += 1
    return repos, pos, bad


# `gh api` allowlist. A call that sends a body is allowed without approval ONLY when its
# endpoint (query/fragment stripped, percent-decoded, host reduced to github.com) is one of
# these REST routes, none of which can merge. Anything else that sends a body (GraphQL in any
# spelling, unknown routes, odd characters) needs `approve merge graphql`. A recognised merge
# route needs the normal merge approval for its repository. Body-less GETs are never gated.
_R = r"repos/([\w.{}-]+)/([\w.{}-]+)/"
SAFE_ROUTES = [re.compile(_R + x, re.I) for x in (
    r"issues/\d+/comments", r"issues/comments/\d+", r"issues/\d+/labels", r"issues/\d+",
    r"labels", r"pulls/\d+/comments", r"pulls/\d+/reviews")]
MERGE_ROUTE = re.compile(_R + r"pulls/(\d+)/merge", re.I)
_BODY_METHODS = {"POST", "PUT", "PATCH", "DELETE"}


_API_BOOL = {"--paginate", "--slurp", "-i", "--include", "--silent", "--verbose"}
_API_VALUE = {"-q", "--jq", "-t", "--template", "-H", "--header", "--cache", "--hostname",
              "-p", "--preview", "-R", "--repo"}
_API_FIELD = {"-f", "-F", "--field", "--raw-field"}


def api_parse(w):
    """Allowlist parse of a `gh api` command -> (sends_body, field values, clean, positionals).
    A call is body-less ONLY if every flag is a known boolean/read-only flag and any method
    is exactly GET or HEAD. Any other dash word, a short-option cluster, or an unparseable
    method counts as sending a body (and clears `clean`, so no safe-route shortcut)."""
    body, clean, values, pos = False, True, [], []
    i, n = 2, len(w)
    while i < n:
        x = w[i]
        if not x.startswith("-") or x == "-":
            pos.append(x)
            i += 1
            continue
        name, eq, val = x.partition("=") if x.startswith("--") else (x, "", "")
        if x in _API_BOOL:
            i += 1
        elif name in _API_VALUE:
            if eq or (i + 1 < n):
                i += 1 if eq else 2
            else:
                body, clean, i = True, False, i + 1
        elif name in ("-X", "--method"):
            v = val if eq else (w[i + 1] if i + 1 < n else "")
            i += 1 if eq else 2
            if v in ("GET", "HEAD"):
                continue
            body = True
            clean = clean and v in ("POST", "PUT", "PATCH", "DELETE")
        elif name == "--input":
            body = True
            i += 1 if eq else 2
        elif name in _API_FIELD:
            body = True
            if eq:
                values.append(val)
                i += 1
            elif i + 1 < n:
                values.append(w[i + 1])
                i += 2
            else:
                clean, i = False, i + 1
        else:
            body, clean = True, False
            i += 1
    return body, values, clean, pos


def normalise_endpoint(e):
    """-> a plain route like 'repos/o/r/issues/1/comments', or None if it is anything odd."""
    e = e.split("#", 1)[0].split("?", 1)[0]
    d = unquote(e)
    if "%" in d:
        return None
    m = re.match(r"https?://([^/]+)/", d, re.I)
    if m:
        if m.group(1).lower() not in ("api.github.com", "github.com"):
            return None
        d = d[m.end():]
    d = d.lstrip("/").rstrip("/")
    if not re.fullmatch(r"[\w.~/{}:-]+", d) or ".." in d.split("/") or "//" in d:
        return None
    return d


def api_check(w, repo, seg):
    """-> None (allowed) or [(slug, target)] for a `gh api` command. Merge mutations and
    merge routes are checked FIRST, whether or not the call looks like it sends a body."""
    if MERGE_MUTATIONS.search(seg):
        return [(repo, "<graphql>")]
    body, values, clean, pos = api_parse(w)
    routes = [normalise_endpoint(e) for e in pos]
    merges_ = []
    for r in routes:
        m = MERGE_ROUTE.fullmatch(r) if r else None
        if m:
            o, rr = m.group(1).lower(), m.group(2).lower()
            merges_.append((repo if (o, rr) == ("{owner}", "{repo}") else f"{o}/{rr}", m.group(3)))
    if merges_:
        return merges_
    if re.search(r"pulls/[^\s]*merge", unquote(seg), re.I):
        return [(repo, "<merge-route>")]
    if not body:
        return None
    if len(routes) == 1 and routes[0] and clean \
            and any(p.fullmatch(routes[0]) for p in SAFE_ROUTES) \
            and not any(re.search(r"[$`@]", v) for v in values):
        return None
    return [(repo, NOT_INLINE)]


# gh top-level commands (gh 2.x). Anything else is a user alias or an extension: it can run
# `pr merge` (or anything) and cannot be inspected, so it is blocked. User-level config
# `gh_allowed_subcommands` lists extra names the human trusts (a project cannot add any).
GH_BUILTIN = {"agent-task", "alias", "api", "attestation", "auth", "browse", "cache", "codespace",
              "completion", "config", "copilot", "extension", "gist", "gpg-key", "help", "issue",
              "label", "licenses", "org", "pr", "preview", "project", "release", "repo", "ruleset",
              "run", "search", "secret", "skill", "ssh-key", "status", "variable", "workflow"}
ALIAS = "<gh-alias>"
# Flags gh accepts before the sub-subcommand: the persistent `-R/--repo` (and `--hostname`) take a
# value; -h/--help/--version are booleans. Cobra strips flags wherever they appear.
_GH_VALUE_FLAGS = {"-R", "--repo", "--hostname"}
_GH_BOOL_FLAGS = {"-h", "--help", "--version"}


def gh_path(w):
    """Walk `gh` arguments like cobra's flag stripping: -> (command path words, index of the first
    path word in `w`, unknown_flag_before_path_complete)."""
    path, first, unknown, i, n = [], None, False, 1, len(w)
    while i < n and len(path) < 2:
        x = w[i]
        if x == "--":
            break
        if x.startswith("-") and x != "-":
            name = x.split("=", 1)[0] if x.startswith("--") else x[:2]
            if name in _GH_VALUE_FLAGS:
                i += 1 if ("=" in x or (len(x) > 2 and not x.startswith("--"))) else 2
                continue
            if x not in _GH_BOOL_FLAGS:
                unknown = True
            i += 1
            continue
        if first is None:
            first = i
        path.append(x)
        # only `pr` and `alias` have a sub-subcommand we care about; others stop at one word
        if path[0] not in ("pr", "alias", "extension", "extensions", "ext"):
            break
        i += 1
    return path, first, unknown


# `gh extension` subcommands that only read. Everything else runs or fetches code and needs an
# exact entry in user-level `gh_allowed_subcommands`, spelled `owner/gh-name`.
_EXT_READONLY = {"list", "ls", "search", "browse"}
_EXT_ENTRY = re.compile(r"[\w.-]+/gh-[\w.-]+")
# flags of each subcommand: (takes a value, boolean)
_EXT_FLAGS = {"install": ({"--pin"}, {"--force"}), "upgrade": (set(), {"--force", "--dry-run"}),
              "create": ({"--precompiled"}, set()), "remove": (set(), set()), "exec": (set(), set())}


def _entries(allowed):
    return [a for a in allowed if isinstance(a, str) and _EXT_ENTRY.fullmatch(a)]


def ext_names(allowed):
    """Top-level command names of the allowlisted extensions: owner/gh-dash -> dash."""
    return {e.rsplit("/", 1)[1].removeprefix("gh-") for e in _entries(allowed)}


def ext_allowed(sub, rest, allowed):
    """May `gh extension <sub> <rest...>` run? Only with exactly one non-flag argument that is an
    allowlisted owner/gh-name (install/create) or its installed name (exec/upgrade/remove).
    Unknown flags, a second argument, `--`, local paths and `upgrade --all`: blocked."""
    if sub not in _EXT_FLAGS:
        return False
    valued, bools = _EXT_FLAGS[sub]
    entries = _entries(allowed)
    args = rest[rest.index(sub) + 1:] if sub in rest else None
    if args is None:
        return False
    pos, i = [], 0
    while i < len(args):
        a = args[i]
        if sub == "exec" and pos:
            break  # the rest belongs to the extension itself
        if a in valued:
            if i + 1 >= len(args):
                return False
            i += 2
            continue
        if a.split("=", 1)[0] in valued and "=" in a or a in bools:
            i += 1
            continue
        if a.startswith("-"):
            return False
        pos.append(a)
        i += 1
    if len(pos) != 1:
        return False
    if sub in ("install", "create"):
        return pos[0] in entries
    return pos[0] in {n for e in entries for n in (e, e.rsplit("/", 1)[1], ext_names([e]).pop())}


def merges(seg, allowed=()):
    """-> None if `seg` is no merge, else [(owner/repo or None for this checkout, PR number)].
    PR number starting with '<' can never be approved."""
    w = words(seg)
    if not w or w[0] != "gh":
        return None
    path, first, unknown = gh_path(w)
    if not path:
        return None
    if path[0] == "alias" and len(path) > 1 and path[1] in ("set", "import"):
        return [(None, ALIAS)]  # an alias can hide `pr merge`; only the human defines aliases
    if path[0] in ("extensions", "ext"):  # cobra aliases of `extension`
        path[0] = "extension"
    if path[0] == "extension" and len(path) > 1:
        if path[1] not in _EXT_READONLY and not ext_allowed(path[1], w[first + 1:], allowed):
            return [(None, ALIAS)]
    if path[0] not in GH_BUILTIN and path[0] not in ext_names(allowed):
        return [(None, ALIAS)]  # alias or extension: cannot be inspected
    is_api = path[0] == "api"
    is_merge = path[0] == "pr" and (path[1:2] == ["merge"] or (
        unknown and "merge" in w[first + 1:]))  # unknown flag before the subcommand: fail closed
    if not (is_api or is_merge):
        return None
    if is_api:  # normalise: gh api <rest>, with any leading -R/--repo flags kept
        w = ["gh", "api"] + w[1:first] + w[first + 1:]
    repos, pos, bad = _scan(w, is_merge)
    norm = [_norm_repo(r) for r in repos]
    if bad or None in norm:
        return [(None, BAD_SELECTOR)]
    urls = [(f"{u.group(1)}/{u.group(2)}".lower(), u.group(3))
            for u in (re.search(r"github\.com/([^/]+)/([^/]+)/pull/(\d+)", x) for x in pos) if u]
    if len(set(norm) | {u[0] for u in urls}) > 1:
        return [(None, BAD_SELECTOR)]
    repo = norm[0] if norm else None
    if is_api:
        return api_check(w, repo, seg)
    out = []
    for x in [p for p in pos if p not in ("pr", "merge")]:
        u = re.search(r"github\.com/([^/]+)/([^/]+)/pull/(\d+)", x)
        if u:
            out.append((f"{u.group(1)}/{u.group(2)}".lower(), u.group(3)))
        elif re.fullmatch(r"#?\d+", x):
            out.append((repo, x.lstrip("#")))
    return out or [(repo, "<current-branch>")]


def main():
    ev = read_event()
    cfg = load_config()
    cmd = bash_command(ev)
    for seg in segments(cmd, GATE):
        found = merges(seg, cfg.get("gh_allowed_subcommands") or [])
        if found is None:
            continue
        for slug, n in found:
            if n == ALIAS:
                block("This `gh` command defines or runs a gh alias or extension (`gh alias "
                      "set/import`, or a subcommand that is not a built-in gh command). An alias "
                      "can hide `gh pr merge`, which this gate cannot inspect. Run the real "
                      "`gh pr merge N -R owner/repo` command instead; the human defines aliases "
                      "or adds trusted extension names to `gh_allowed_subcommands` in user-level "
                      "config.")
            if n == BAD_SELECTOR:
                block("`gh` repo selectors in this merge command are conflicting or not a plain "
                      "owner/repo (-R/--repo, PR URL). Use one explicit `-R owner/repo`.")
            if slug is None:
                block(f"`gh` merge-path command ({n}) does not name its repository. Remotes, "
                      "GH_REPO and gh's default can change between approval and execution (even "
                      "inside the same command line), so every merge must carry an explicit "
                      "`-R owner/repo` (or a PR URL) matching the repository that was approved.")
            if n.startswith("<") or not find_approval(cfg, "merge", n, slug):
                where = f" in {slug}" if slug else ""
                what = ("`gh api` call that sends a body to an endpoint not on the safe-route list "
                        "(GraphQL, unknown route, or file/shell-expanded fields; cannot be inspected "
                        "for merge mutations)" if n == NOT_INLINE else f"`gh pr merge` on PR {n}")
                block(f"{what}{where} needs the human to type 'approve merge "
                      f"{'graphql' if n == NOT_INLINE else 'N'}' "
                      f"for that PR number from a checkout of that repository (valid "
                      f"{cfg['approval_ttl_hours']}h). Ask, then stop. A green check, an earlier "
                      "'merge when ready', approval of another PR or another repository, or a "
                      "GraphQL merge does not count.")
    sys.exit(0)


GATE = r"\bgh\b"

if __name__ == "__main__":
    run_hook(main, GATE)
