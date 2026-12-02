# agenticks Claude Code plugins

A Claude Code plugin marketplace.

| Plugin | What it does |
|---|---|
| [agentunion-guardrails](plugins/agentunion-guardrails) | Hooks that stop secret dumps, destructive cleanup, builds on a full disk and duplicate browser launches. With a `.factory/` folder they also require human approval for merge and deploy, test evidence before commit, a scope check before a PR, and a retry budget. |

## Install

```
claude plugin marketplace add agenticks/claude-plugins
claude plugin install agentunion-guardrails@agentunion
```

Inside a session: `/plugin marketplace add agenticks/claude-plugins`, then `/plugin install agentunion-guardrails@agentunion`.

See the plugin's [README](plugins/agentunion-guardrails/README.md) for what each hook blocks, configuration and its threat model. Run its tests with `bash plugins/agentunion-guardrails/tests/dry_run.sh`.

Licensed under Apache-2.0.
