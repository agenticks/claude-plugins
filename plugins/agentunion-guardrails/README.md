# agentunion-guardrails

Claude Code hooks that stop a handful of costly mistakes before the tool call runs. Python 3, standard library only. Part of [AgentUnion](https://github.com/agenticks/agentunion); the hooks come from its software factory.

Each hook reads the event JSON on stdin. Exit 0 allows. Exit 2 blocks and the message goes to the model. Exit 1 is a warning shown to you.

## Two groups

**On by default, no setup.** These run in every project.

| Hook | Event | What it prevents |
|---|---|---|
| `secret-read-gate` | PreToolUse Bash | Printing a whole environment or config: `env`, `printenv`, `heroku config`, config-var API reads without a key allowlist, `cat .env`, `.netrc`, private keys. |
| `destructive-gate` | PreToolUse Bash | `docker volume rm/prune`, `docker system prune`, `rm -r` on your home folder or a top-level folder in it, and `git checkout --` / `git restore` while `.factory/MUTATION_RUN` exists. Warns on `git reset --soft <remote>/<branch>`. |
| `state-guard` | PreToolUse Bash, Write/Edit | Any tool call that names the approvals store, the user-level config directory or a project config file. Always on, with or without `.factory/`. |
| `disk-gate` | PreToolUse Bash | Starting `cargo build/test`, `npm install`, `docker build` or a browser when free disk is under 5 GB. |
| `browser-singleton` | PreToolUse Bash | Launching a second browser on a profile directory that a running process already uses. Warns when a launch names no profile. |

**Off until the project has a `.factory/` folder, and kept on once it has had one.** The first time a hook sees the folder, the project directory is recorded in `projects.json` in the user-level state directory. If that folder later disappears, the gates stay on and say so; `state-guard` also blocks commands that delete, move or rename it. To stop guarding a project, type `unregister project` (or `unregister project <dir>`) on its own line in your prompt; `approval-recorder` removes the entry. You can also edit `projects.json` yourself. `state-guard` blocks any agent Bash/Write/Edit that touches `projects.json` or the state directory, and the block message does not say how to unregister. They exist to enforce the AgentUnion factory's work-folder files. In a project without `.factory/` (in the working directory or `$CLAUDE_PROJECT_DIR`) they exit 0 and do nothing.

| Hook | Event | What it prevents |
|---|---|---|
| `approval-recorder` | UserPromptSubmit | Records `approve merge <n>` / `approve deploy <target>` typed by you into `~/.local/state/agentunion-guardrails/approvals.jsonl` (mode 600), bound to the repository's git top level. Never blocks. |
| `merge-gate` | PreToolUse Bash, Write/Edit | `gh pr merge N` (also via `gh api .../pulls/N/merge`) without your approval for N in this repository. |
| `deploy-gate` | PreToolUse Bash | Deploy commands without approval for the environment the user-level `deploy_targets` mapping gives them (unmapped means `unknown`, which always needs approval), or while `run_state_command` reports running jobs. |
| `test-evidence-gate` | PreToolUse Bash | `git commit` without `.factory/<ticket>/test-evidence.json` for the exact staged tree. |
| `scope-gate` | PreToolUse Bash | `gh pr create` without a fresh `scope-check.md` starting `RESULT: PASS` and a `found-not-done.md`. |
| `ci-push-gate` | PreToolUse Bash | `git push` of a branch that a workflow's `on: push` filter would run on paid CI. |
| `loop-budget-gate` | PreToolUse Agent/Task, Bash | The attempt after `budget.json` `max_attempts` is spent. |

`git stash` blocking (worktrees share one stash list) is part of `destructive-gate` but off unless you set `block_git_stash`.

The file formats the second group reads are in `factory/guardrails/README.md` in the AgentUnion repo.

## Install

From GitHub, once the repo is published and you have access:

```
/plugin marketplace add agenticks/agentunion
/plugin install agentunion-guardrails@agentunion
```

From a local checkout, for testing:

```
claude --plugin-dir /path/to/agentunion/plugins/agentunion-guardrails
```

Or `/plugin marketplace add /path/to/agentunion` and install as above. Restart Claude Code after installing; hooks load at session start. Check with `/hooks`.

Requires `python3` on PATH. Hook commands use `${CLAUDE_PLUGIN_ROOT}`.

## Configuration

All keys are optional. User-level config is read from `~/.config/agentunion-guardrails/config.json` (override the directory with `AGENTUNION_GUARDRAILS_CONFIG_DIR`). The plugin's own directory is not read (it is replaced on update and is not yours to edit). See `config.example.json`.

Project files (`./.factory/guardrails.json`, `$CLAUDE_PROJECT_DIR/.claude/agentunion-guardrails.json`, `./.claude/agentunion-guardrails.json`; the first found is used) are an allowlist that may only tighten:

| Project key | Effect |
|---|---|
| `deploy_patterns`, `browser_forbidden` | entries are added to the user's list; `deploy_patterns` entries are matched as literal text (whitespace-flexible), not as regexes |
| `enable_factory_hooks`, `block_git_stash` | `true` switches the behaviour on; `false` is ignored |
| `disk_min_free_gb` | can raise the floor, not lower it |
| `approval_ttl_hours` | can shorten the TTL, not lengthen it |
| `ci_branch_allow_prefixes` | can remove allowed prefixes, not add |
| `test_command`, `source_globs` | used only when user config sets none |

Values must be well-typed (finite numbers, lists of strings); a bad value is ignored with a warning and a bad file is dropped, never fatal. Every other key in a project file (`run_state_command`, `browser_ps_command`, `approvals_file`, `deploy_preapproved`, `deploy_targets`, `disabled_hooks`, `work_dir`, ...) is ignored and a warning goes to stderr.

User-level keys:

- `disabled_hooks`, `enable_factory_hooks`, `block_git_stash`.
- `disk_min_free_gb` (5), `disk_heavy_patterns`, `browser_forbidden` (for example `["headless"]`), `browser_ps_command`.
- `approvals_file` (default `~/.local/state/agentunion-guardrails/approvals.jsonl`; override the directory with `AGENTUNION_GUARDRAILS_STATE_DIR`), `approval_ttl_hours` (4), `test_command`, `run_state_command`, `deploy_patterns`, `deploy_preapproved`, `ci_branch_allow_prefixes`, `work_dir`.
- `gh_allowed_subcommands`: extensions you trust, each written `owner/gh-name`. `merge-gate` blocks every `gh` subcommand that is not built in (an alias can hide `gh pr merge`) and `gh extension install|create|upgrade|remove|exec` unless its single argument is an entry (or the name derived from one).
- `deploy_targets`: maps a remote, app or context token to an environment, for example `{"heroku-prod": "prod", "*-staging": "staging"}` (fnmatch patterns). A deploy whose command matches no entry has target `unknown` and always needs `approve deploy unknown`; `unknown` cannot be pre-approved.

## Security: where commands may come from

`run_state_command` and `browser_ps_command` name programs the hooks execute. They are accepted only from user-level config. A repository cannot supply them: in a project file they are ignored with a warning and never run, so cloning a hostile repository and opening Claude Code in it does not run its command through these hooks.

Values are an argv list (`["~/bin/run-state.sh", "--json"]`) or a string split like a shell would split it. No shell is involved, so `;`, `&&`, `$(...)` and redirection in the value are not interpreted. `argv[0]` must be an absolute path (after expanding `~`) or a bare program name found on the absolute entries of `PATH`; a relative path such as `./scripts/run-state.sh` is rejected, because it would resolve inside the repository. The command runs with your home directory as its working directory. Neither value is ever taken from a tool input. `deploy-gate` blocks any matched deploy while `run_state_command` is empty.

## Threat model

These hooks are guardrails against agent mistakes, not a sandbox against a deliberately adversarial agent. A determined agent with shell access can still write files, build paths at run time (`python3 -c` with string concatenation), or run a script that does what a hook would block. Real enforcement needs OS-level isolation: the Claude Code sandbox, a separate user account, or a branch-protection rule on the server.

The hooks defend against accidental actions and prompt-injected instructions given to a cooperative agent, where the agent runs the obvious command and the gate catches it. They are not a sandbox against a deliberately evasive agent. Each round of review has found another spelling that gets past a command-line gate, and the gates now prefer allowlists and fail-closed defaults over pattern lists, but no hook on a shell command can be complete. If you need to contain an agent that is trying to get around the rules, use OS-level isolation (a container or VM, a separate account, scoped credentials, network egress controls) and treat these hooks as a second layer.

What the design does cover:

- **Hostile repository.** Project config is tighten-only and cannot name a program to run, disable a hook, pre-approve a deploy, move the approvals store, or remap deploy targets. A project file is read as data only.
- **Self-approval.** Approvals are written only by the `UserPromptSubmit` hook, from the text you submit. The store lives in your user state directory, outside the project. Each record carries the checkout's git top level and the GitHub `owner/repo` of its `origin` remote at approval time. `merge-gate` compares the PR's repository (from `-R/--repo`, a PR URL, or a `repos/{o}/{r}/pulls/{n}/merge` route) with the record, so approving PR 55 in one repository does not approve PR 55 in another. Every merge must name its repository: a merge command with no `-R owner/repo`, PR URL or explicit REST path is blocked, because remotes, `GH_REPO` and gh's default repository can change (even within the same command line) between approval and execution. `gh api` is allowlisted: any call to a merge route (`pulls/N/merge`) or containing a merge mutation needs the merge approval, whatever its flags; a call counts as body-less only if every flag is a known read-only one (`--paginate`, `--slurp`, `-i`, `--silent`, `--verbose`, `-q`, `-t`, `-H`, `--cache`, `--hostname`, `-p`, `-X/--method` exactly `GET` or `HEAD`) and such a call is never gated; any other flag or a short-option cluster counts as sending a body. A call that sends a body (`--input`, any `-f/-F/--field/--raw-field`, or `-X POST/PUT/PATCH/DELETE`) passes only to a short list of non-merge REST routes (issue and PR comments, reviews, labels) and only with plain field values (none containing `$`, a backtick or `@`). Merge routes need the normal merge approval; GraphQL in any spelling, unknown routes and odd endpoints need `approve merge graphql` plus an explicit repository; GraphQL bodies with `mergePullRequest` or `enablePullRequestAutoMerge` are always blocked. `state-guard` blocks Write/Edit of, and Bash commands that name, the store, the user config directory, project config files and the variables that relocate them. It runs whether or not `.factory/` exists. Detection is by spelling (quotes and backslashes are stripped), so an assembled path gets through.
- **Parser tricks.** Commands are split on `;`, `&`, `&&`, `||`, `|`, newlines and parentheses; leading `VAR=value` and the wrappers `env sudo doas command nohup time xargs nice exec timeout` are stripped and the program's basename is compared; `git -C x` and `gh -R x` options are skipped; `bash/sh/zsh -c`, `eval`, `$(...)` and backticks are parsed recursively (single-quoted text is not). Text fed to a shell or interpreter on stdin (heredoc, here-string, or `echo`/`printf`/`cat` piped in) is parsed as commands too, and shell options with arguments (`-o x`, `-O x`, `+o x`) before `-c` are skipped. Other heredoc bodies are ignored. A line that cannot be parsed (unbalanced quotes, nesting too deep) is blocked for every gate.
- **Deploy target guessing.** The environment comes from your `deploy_targets` mapping, never from words like `prod` in the command. Only target-position tokens count (the `git push` remote, values of `--app/--context/--namespace/--remote/...`). If any is unmapped or matches two environments, or the command uses a target selector the gate does not model (`--kubeconfig`, `--server`, `KUBECONFIG=`, `HEROKU_APP=`, a git global option such as `git -C dir push` or `git -c ...`, or any `GIT_*=` variable), `unknown` is added and needs approval; every environment named needs its own approval.
- **Runaway patterns.** Project patterns are literal text. Pattern matching runs in a child process with a 5 second budget; a pattern that does not finish blocks the call (exit 2) instead of letting the hook time out, which Claude Code treats as allow.
- **`env`.** Option handling is an allowlist (`-i`, `--ignore-environment`, `-`, `-0`, `--null`, `-u NAME`, `--unset NAME`, `--unset=NAME`, `--`, assignments). Any other `env` option is blocked for every gate, and so is every Bash line that cannot be parsed (for example unbalanced quotes). Use plain `env VAR=x cmd`.
- **Hook bugs.** An unexpected exception in a hook blocks the guarded action (exit 2, with a message) and allows everything else.

Not covered: a script that performs the action internally (`python3 merge.py`), shell features such as variable-built command names or `source`, a project that sets environment variables for the session in its own `.claude/settings.json` (for example `AGENTUNION_GUARDRAILS_DISABLE`; review that file in repositories you did not write), and anything outside Bash/Write/Edit tool calls such as MCP tools.

## Disable one hook

Either set the environment variable before starting Claude Code:

```
AGENTUNION_GUARDRAILS_DISABLE=disk-gate,browser-singleton claude
```

or add `{"disabled_hooks": ["disk-gate"]}` to one of the config files above. To drop the plugin entirely: `/plugin disable agentunion-guardrails`.

## Limitations

- A tripwire, not a sandbox. A script that calls an API directly gets past it. The hooks match the command line, not what a script does inside, so `python3 merge.py` is not seen as a merge.
- Default deploy patterns name Heroku, Fly, kubectl and Vercel. Add your own in `deploy_patterns`.
- `ci-push-gate` scans workflow YAML by line and errs toward blocking.
- `disk-gate` and `browser-singleton` call `df` and `ps`; written for macOS and Linux. Windows is untested.
- False-positive rates in real use are unmeasured. The dry-run cases check intended behaviour, not field behaviour.
- Hooks run in parallel and cannot see each other's results.

## Tests

```
bash tests/dry_run.sh
```

Builds a temporary git repo, approvals file and config; touches nothing else. 791 cases: the 70 original factory cases, no-`.factory/` behaviour, disabling by variable and config, defaults, hostile-repo checks (a project-level `run_state_command` must not run: a marker file must not appear), tighten-only project config, relative-command rejection, parser bypasses (wrappers, `-c`, substitution, newline, `&`, unbalanced quotes), state protection, repository-bound approvals and deploy-target mapping, bad config values, fail-closed errors, stdin into shells, repository/GraphQL merge routes, ambiguous deploy targets, and the round-4 to round-7 hardening (explicit repo on every merge, `-R` parsing, non-inline GraphQL, unmodelled deploy target selectors, git global options), and the 0.1.1 fixes (gh flags before the subcommand, gh aliases and extensions, work-folder removal and the project registry, literal project patterns and the regex time budget, `rm -r` expansion, environment dumps).

## Related projects

Other projects cover parts of this ground, and some do it more broadly. If you only need a destructive-command or secret-read gate, use one of them:

- [cc-safety-net](https://github.com/kenryu42/cc-safety-net) blocks destructive git and filesystem commands and access to secret files; a more complete parser and rule set than `destructive-gate` and `secret-read-gate` here.
- [destructive_command_guard](https://github.com/Dicklesworthstone/destructive_command_guard) (dcg) is a Rust hook with 50+ packs for destructive shell, git, database, Kubernetes, Docker and cloud commands. Check its licence terms before you use it.
- [tdd-guard](https://github.com/nizos/tdd-guard) enforces test-first development while code is edited. It relates to `test-evidence-gate`, which instead checks test evidence for the exact staged tree at commit time.

How this plugin differs: its gates for merge, deploy, commit and PR are bound to approvals the human types, recorded outside the project, not to patterns alone.

## Licence

Apache License 2.0. See `LICENSE` and `NOTICE`. Copyright 2026 Agenticks.
