# Changelog

## 0.1.6

- Every Bash line that cannot be tokenized (unbalanced quotes, nesting too deep, an unparseable `bash -c` or `$(...)` body) is now blocked centrally by `segments()`, for every gate including the always-on `state-guard`, with a message asking for a well-quoted command. The 0.1.5 text match for the word `env` on such lines is gone: it missed quote-split spellings (`e"n"v -S 'rm -rf ~`, `\env`), and a line that does not parse cannot run correctly in a shell anyway. The coarse-split fallback is removed.
- Tests: 753 -> 791. Two tests that expected an unparseable line to pass now expect a block.

## 0.1.5

`env` option handling is now allowlist-only, by design. The guardrails no longer model env's option grammar (GNU and BSD differ, and every round found another spelling).

- In the shared parser, an `env` word sequence is accepted only if every option before the command is exactly `-i`, `--ignore-environment`, `-`, `-0`/`--null`, `-u NAME`, `--unset NAME`, `--unset=NAME` or `--`, followed by `NAME=VALUE` assignments; `--help`/`--version` only alone. Any other option token (clusters such as `-ui`/`-Ci`/`-iv`, `-a`/`--argv0`, `-P`, `-L`, `-U`, `-C`, `-S`, signal options, `--debug`, abbreviations such as `--unse`/`--ch`/`--ignore-e`, anything unknown) blocks every gate centrally with "use plain `env VAR=x cmd`". The prefix-resolution code of 0.1.4 is removed.
- `env` with no command (or only `-0`/`--null`, `-u`, assignments) still prints the inherited environment and is blocked by `secret-read-gate`; `-i`, `--ignore-environment` and `-` clear it first and pass.
- A line that cannot be tokenized (for example unbalanced quotes) and contains the word `env` is blocked centrally, because the allowlist could not run on it.

Tests: 664 -> 753. Expectations that became stricter flipped (`--unse`, `--ch`, `--chdir=`, `--ignore-e`, `-i -v` now block).

## 0.1.4

- Fix (regression in 0.1.3): `env -S 'rm -rf ~'` or `env -S 'gh pr merge 1'` was blocked only by `secret-read-gate`. The shared parser (`segments()`) now blocks, for every gate (and always-on `state-guard`), any `env` using `-S`, `-SVAL`, `--split-string[=VAL]`, or a long option that is unknown or ambiguous.
- `env` long options are resolved like GNU getopt (unique prefixes: `--sp`, `--split`, `--unse`, `--ch`, `--ignore-e`). Any prefix of `--split-string` is blocked; `--unset`/`--chdir` and their prefixes take a value (`=` form or next word), which is skipped; `--` ends options.

Tests: 614 -> 664.

## 0.1.3

Simpler, fail-closed rules instead of more parsing.

- secret-read-gate: any `env` using `-S`, `-SVAL`, `--split-string[=VAL]` (also inside a cluster such as `-iS`, or before a command) is blocked; use `env VAR=x cmd`. `env` with no command counts as clearing the environment only with a lone `-i`, `--ignore-environment` or `-`; the values of `-u`/`-C` are skipped, and combined clusters (`-iv`, `-ui`, `-Ci`) never count, so those print the environment and are blocked. The `env -S` command string is no longer parsed.
- merge-gate: extension allowlist entries in `gh_allowed_subcommands` must be `owner/gh-name`; plain names are ignored. `gh extension install|create` needs exactly one argument equal to an entry, and `exec|upgrade|remove` the installed name derived from an entry. Only `--pin V`, `--force`, `--dry-run`, `--precompiled V` are understood; an unknown flag, `--`, a second argument, a local path, a URL, `upgrade --all` or a missing flag value blocks. `list`, `search`, `browse` still pass. `gh <name>` runs only built-ins and names derived from entries.

Tests: 557 -> 614.

## 0.1.2

- Registry: the `_common.py unregister` command is gone and no block message names a way to unregister. Only the human can unregister a project, by typing `unregister project [dir]` in a prompt (`approval-recorder`) or by editing `projects.json`. `state-guard` blocks agent access to `projects.json`, the state directory, and commands that name an unregister function.
- merge-gate: `gh extension exec|install|create|upgrade` (also `ext`, `extensions`) is blocked unless the extension name is in user-level `gh_allowed_subcommands`.
- secret-read-gate: `env -S` / `--split-string` is exempt only when the string holds a command word; `env -S ''`, `-S 'A=1'` and `--split-string ''` are dumps. `env -i` and `env - A=1` (cleared environment) stay allowed; no form that prints the inherited environment passes.

Tests: 514 -> 557.

## 0.1.1

Security fixes from the round-8 review.

- merge-gate: `gh` arguments are walked like cobra's flag stripping, so `gh pr -R o/r merge N`, `gh pr --repo o/r merge N`, `gh --hostname h pr merge N` and `gh -R o/r api .../merge` are seen as merges. A `gh pr` command with an unknown flag before the sub-subcommand and a `merge` word after it is treated as a merge. `gh alias set|import`, and any subcommand that is not a built-in gh command (an alias or an extension), are blocked because an alias can hide `gh pr merge`. User-level `gh_allowed_subcommands` lists extension names you trust.
- Work folder: `state-guard` blocks Bash commands that delete, move or rename the work folder (`rm`, `rmdir`, `mv`, `find -delete`, `git clean -d`, globs, `cd x && rm`) and a Write/Edit that replaces it with a file. Project directories that had a work folder are remembered in `projects.json` in the user-level state directory (not in the project); if a registered project loses its folder, the factory gates stay on and say how to re-enable (`mkdir .factory`) or unregister (`python3 hooks/scripts/_common.py unregister <dir>`).
- Project config: `deploy_patterns` from a project file are matched as literal text (whitespace-flexible), never as regexes, so a repository cannot ship a catastrophic pattern. Pattern matching runs in a child process with a time budget (5 s, `AGENTUNION_GUARDRAILS_REGEX_BUDGET`); a pattern that does not finish blocks the call instead of timing out the hook (which Claude Code treats as allow). User-level patterns may still be regexes.
- destructive-gate: `rm -r` targets are expanded before the check (`$HOME`, `${HOME}`, `"$HOME"/`, `~`, `~user`, `{a,b}`, globs). `/`, `/*`, other users' homes and top-level system folders are blocked, and so are `$VAR`, `$(...)` and backtick arguments that leave only slashes or globs (`$X`, `$X/`, `$X/*`). `$TMPDIR/build` style paths stay allowed.
- secret-read-gate: `env` with only flags or assignments and no command, `printenv` with no variable names, `export -p`, `declare`/`typeset` with no names (`-p`, `-x`, `-px`) and `compgen -v/-e/-A variable` are blocked. `env VAR=x cmd`, `env -i`, `env -S`, `printenv NAME`, `declare -p NAME` and `set -euo pipefail` still pass.

Tests: 368 -> 514 cases.

## 0.1.0

First public release.
