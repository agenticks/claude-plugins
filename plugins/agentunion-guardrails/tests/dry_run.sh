#!/usr/bin/env bash
# Dry run of every guardrail hook against sample events. Touches nothing
# outside a temp dir: its own git repo, approvals file and config.
set -u
HOOKS="$(cd "$(dirname "$0")/../hooks/scripts" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
pass=0; fail=0

cfg() {  # cfg <run_state_command> <preapproved-json>
  mkdir -p "$T/cfg"; cat > "$T/cfg/config.json" <<EOF
{"approvals_file": "$T/approvals.jsonl", "approval_ttl_hours": 4, "work_dir": ".factory",
 "test_command": "npm test", "run_state_command": "$1", "deploy_preapproved": $2,
 "deploy_targets": {"heroku-prod": "prod", "heroku-staging": "staging", "*-live": "prod"},
 "deploy_patterns": ["\\\\bgit\\\\s+push\\\\s+\\\\S*(heroku|deploy|prod)\\\\S*", "\\\\bkubectl\\\\s+apply\\\\b"],
 "ci_branch_allow_prefixes": ["wip/"],
 "browser_forbidden": ["headless"], "browser_ps_command": "cat $T/ps.txt", "disk_min_free_gb": 0.001, "block_git_stash": true}
EOF
}
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"
export AGENTUNION_GUARDRAILS_STATE_DIR="$T/state"

bash_ev() { python3 -c 'import json,sys;print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$1"; }
write_ev() { python3 -c 'import json,sys;print(json.dumps({"tool_name":"Write","tool_input":{"file_path":sys.argv[1],"content":"x"}}))' "$1"; }
prompt_ev() { python3 -c 'import json,sys;print(json.dumps({"prompt":sys.argv[1],"session_id":"t"}))' "$1"; }

expect() {  # expect <code> <hook> <label> <json>
  local want=$1 hook=$2 label=$3 json=$4 got
  echo "$json" | python3 "$HOOKS/$hook.py" >/dev/null 2>"$T/err"; got=$?
  if [ "$got" = "$want" ]; then pass=$((pass+1)); printf 'ok   %-20s %-48s exit %s\n' "$hook" "$label" "$got"
  else fail=$((fail+1)); printf 'FAIL %-20s %-48s want %s got %s: %s\n' "$hook" "$label" "$want" "$got" "$(head -c 200 "$T/err")"; fi
}

cfg "true" "[]"
cd "$T" && git init -q repo && cd repo && git config user.email t@example.invalid && git config user.name t
mkdir -p .factory src .github/workflows && echo 'x' > src/a.ts && echo '# r' > README.md
git add . && git commit -qm init
git remote add origin https://github.com/acme/main.git

# merge-gate
expect 2 merge-gate "merge without approval"            "$(bash_ev 'gh pr merge 12 --squash')"
expect 0 merge-gate "unrelated gh command"              "$(bash_ev 'gh pr list')"
expect 2 state-guard "agent writes approvals file"       "$(write_ev "$T/approvals.jsonl")"
expect 2 state-guard "agent appends approvals via bash"  "$(bash_ev "echo x >> $T/approvals.jsonl")"
expect 0 approval-recorder "human types approve merge 12" "$(prompt_ev 'looks good
approve merge 12')"
expect 0 merge-gate "merge after human approval"        "$(bash_ev 'gh pr merge 12 --squash -R acme/main')"
expect 2 merge-gate "approval does not cover PR 13"     "$(bash_ev 'gh pr merge 13 -R acme/main')"
expect 2 merge-gate "chained merge of unapproved PR"    "$(bash_ev 'gh pr merge 12 && gh pr merge 13')"

# deploy-gate
expect 2 deploy-gate "prod deploy without approval"     "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 0 approval-recorder "human types approve deploy prod" "$(prompt_ev 'approve deploy prod')"
expect 0 deploy-gate "approved, run_state idle"         "$(bash_ev 'git push heroku-prod HEAD:main')"
cfg "echo job-42 RUNNING" "[]"
expect 2 deploy-gate "approved, but a job is running"   "$(bash_ev 'git push heroku-prod HEAD:main')"
cfg "" '["staging"]'
expect 2 deploy-gate "preapproved staging, no run_state" "$(bash_ev 'git push heroku-staging HEAD:main')"
cfg "true" '["staging"]'
expect 0 deploy-gate "preapproved staging, idle"        "$(bash_ev 'git push heroku-staging HEAD:main')"
expect 0 deploy-gate "ordinary push to origin"          "$(bash_ev 'git push origin feat/x')"

# test-evidence-gate
echo 'y' >> src/a.ts && git add src/a.ts
expect 2 test-evidence-gate "commit with no evidence"   "$(bash_ev 'git commit -m change')"
mkdir -p .factory/t1
TREE=$(git write-tree)
printf '{"command":"npm test","exit_code":0,"tree":"%s","passed":3,"failed":0}' "$TREE" > .factory/t1/test-evidence.json
expect 0 test-evidence-gate "evidence matches staged tree" "$(bash_ev 'git commit -m change')"
printf '{"command":"npm run unit","exit_code":0,"tree":"%s"}' "$TREE" > .factory/t1/test-evidence.json
expect 2 test-evidence-gate "evidence from another command" "$(bash_ev 'git commit -m change')"
printf '{"command":"npm test","exit_code":1,"tree":"%s","failures":["a","b"],"baseline_failures":["a","b"]}' "$TREE" > .factory/t1/test-evidence.json
expect 0 test-evidence-gate "failures all on baseline"  "$(bash_ev 'git commit -m change')"
printf '{"command":"npm test","exit_code":1,"tree":"%s","failures":["a","c"],"baseline_failures":["a"]}' "$TREE" > .factory/t1/test-evidence.json
expect 2 test-evidence-gate "new failure not on baseline" "$(bash_ev 'git commit -m change')"
printf '{"command":"npm test","exit_code":0,"tree":"%s"}' "$TREE" > .factory/t1/test-evidence.json
echo 'z' >> src/a.ts && git add src/a.ts
expect 2 test-evidence-gate "edit after the run (stale)" "$(bash_ev 'git commit -m change')"
git reset -q src/a.ts && echo doc >> README.md && git add README.md
expect 0 test-evidence-gate "docs-only commit"          "$(bash_ev 'git commit -m docs')"
git commit -qm docs && git checkout -q -- src/a.ts

# scope-gate
rm -rf .factory && mkdir .factory
expect 2 scope-gate "no work folder"                    "$(bash_ev 'gh pr create --base staging --fill')"
mkdir -p .factory/t1 && printf 'RESULT: FAIL\nAC-2 has no evidence\n' > .factory/t1/scope-check.md
expect 2 scope-gate "scope check failed"                "$(bash_ev 'gh pr create --fill')"
printf 'RESULT: PASS\n' > .factory/t1/scope-check.md
expect 2 scope-gate "no found-not-done list"            "$(bash_ev 'gh pr create --fill')"
echo none > .factory/t1/found-not-done.md
expect 0 scope-gate "pass + found-not-done"             "$(bash_ev 'gh pr create --fill')"
expect 0 scope-gate "unrelated command"                 "$(bash_ev 'gh pr view 3')"

# secret-read-gate
expect 2 secret-read-gate "heroku config dump"          "$(bash_ev 'heroku config -a app')"
expect 0 secret-read-gate "heroku config:get named key" "$(bash_ev 'heroku config:get FEATURE_X -a app')"
expect 2 secret-read-gate "bare env"                    "$(bash_ev 'env')"
expect 2 secret-read-gate "env piped to grep"           "$(bash_ev 'env | grep URL')"
expect 2 secret-read-gate "cat .env"                    "$(bash_ev 'cat .env')"
expect 2 secret-read-gate "cat ~/.netrc"                "$(bash_ev 'cat ~/.netrc')"
expect 2 secret-read-gate "config-vars API, no allowlist" "$(bash_ev 'curl -s https://api.example.invalid/apps/x/config-vars | jq .')"
expect 0 secret-read-gate "config-vars with allowlist"  "$(bash_ev "curl -s https://api.example.invalid/apps/x/config-vars | python3 -c \"import json,sys;d=json.load(sys.stdin);[print(k,d[k]) for k in ('FLAG_A','FLAG_B')]\"")"
expect 0 secret-read-gate "cat README"                  "$(bash_ev 'cat README.md')"

# ci-push-gate
printf 'name: ci\non:\n  push:\n    branches: [main, staging]\n  pull_request:\n' > .github/workflows/ci.yml
expect 2 ci-push-gate "push to CI-triggering branch"    "$(bash_ev 'git push origin staging')"
expect 0 ci-push-gate "push feature branch"             "$(bash_ev 'git push -u origin feat/x')"
printf 'name: ci\non: [push, pull_request]\n' > .github/workflows/ci.yml
expect 2 ci-push-gate "on: [push] covers every branch"  "$(bash_ev 'git push origin feat/x')"
expect 0 ci-push-gate "allowed prefix"                  "$(bash_ev 'git push origin wip/bisect-1')"
printf 'name: ci\non:\n  pull_request:\n  schedule:\n    - cron: "0 0 * * *"\n' > .github/workflows/ci.yml
expect 0 ci-push-gate "workflow without push trigger"   "$(bash_ev 'git push origin feat/x')"

# destructive-gate
expect 2 destructive-gate "docker volume prune"         "$(bash_ev 'docker volume prune -f')"
expect 2 destructive-gate "docker volume rm"            "$(bash_ev 'docker volume rm abc123')"
expect 2 destructive-gate "docker system prune"         "$(bash_ev 'docker system prune -a')"
expect 2 destructive-gate "rm -rf home folder"          "$(bash_ev 'rm -rf ~/Documents')"
expect 0 destructive-gate "rm -rf build dir"            "$(bash_ev 'rm -rf ./build')"
expect 2 destructive-gate "git stash"                   "$(bash_ev 'git stash push -m wip')"
mkdir -p .factory && touch .factory/MUTATION_RUN
expect 2 destructive-gate "git checkout -- during mutation" "$(bash_ev 'git checkout -- src/a.ts')"
rm .factory/MUTATION_RUN
expect 0 destructive-gate "git checkout -- otherwise"   "$(bash_ev 'git checkout -- src/a.ts')"
expect 1 destructive-gate "reset --soft onto remote warns" "$(bash_ev 'git reset --soft origin/staging')"

# loop-budget-gate
agent_ev() { python3 -c 'import json;print(json.dumps({"tool_name":"Agent","tool_input":{"prompt":"fix it"}}))'; }
rm -rf .factory && mkdir -p .factory/t1
expect 0 loop-budget-gate "no budget file, no limit"      "$(agent_ev)"
echo '{"step":"build","max_attempts":2,"attempts":0}' > .factory/t1/budget.json
expect 0 loop-budget-gate "attempt 1 of 2"                "$(agent_ev)"
expect 0 loop-budget-gate "attempt 2 of 2 (test command)" "$(bash_ev 'npm test -- --run')"
expect 2 loop-budget-gate "attempt 3 over budget"         "$(agent_ev)"
expect 0 loop-budget-gate "uncounted command"             "$(bash_ev 'git status')"

# browser-singleton
cfg "true" "[]"
: > "$T/ps.txt"
BR='/Applications/Brave Browser.app/Contents/MacOS/Brave Browser'
expect 0 browser-singleton "first launch, profile not live"   "$(bash_ev "$BR --user-data-dir=$T/prof1 --window-position=-3000,0")"
echo "$BR --user-data-dir=$T/prof1 --remote-debugging-port=9333" > "$T/ps.txt"
expect 2 browser-singleton "second launch, same profile live" "$(bash_ev "$BR --user-data-dir=$T/prof1 --window-position=-3000,0")"
expect 2 browser-singleton "same profile, space form"         "$(bash_ev "chromium --user-data-dir $T/prof1")"
expect 0 browser-singleton "different profile dir"            "$(bash_ev "$BR --user-data-dir=$T/prof2")"
expect 2 browser-singleton "headless is forbidden"            "$(bash_ev "chromium --headless --user-data-dir=$T/prof3")"
expect 0 browser-singleton "kill by exact profile dir"        "$(bash_ev "pkill -f -- --user-data-dir=$T/prof1")"
expect 0 browser-singleton "ps check is not a launch"         "$(bash_ev "ps aux | grep chromium")"
expect 1 browser-singleton "launch with no profile warns"     "$(bash_ev "chromium https://app.example.test")"
expect 0 browser-singleton "non-browser command"              "$(bash_ev 'npm test')"

# disk-gate
expect 0 disk-gate "cargo build, enough free space"           "$(bash_ev 'cargo build --release')"
expect 0 disk-gate "light command"                            "$(bash_ev 'ls -la')"
python3 - "$T/cfg/config.json" <<'PY'
import json,sys
c=json.load(open(sys.argv[1])); c["disk_min_free_gb"]=1e9; json.dump(c,open(sys.argv[1],"w"))
PY
expect 2 disk-gate "cargo build, disk under threshold"        "$(bash_ev 'cargo build --release')"
expect 2 disk-gate "npm install, disk under threshold"        "$(bash_ev 'cd app && npm install')"
expect 2 disk-gate "browser launch, disk under threshold"     "$(bash_ev "chromium --user-data-dir=$T/prof9")"
expect 0 disk-gate "light command, disk under threshold"      "$(bash_ev 'git status')"
cfg "true" "[]"

# --- plugin behaviour: no .factory/ work folder means the factory hooks allow
cfg "true" "[]"
cd "$T" && mkdir bare && cd bare && git init -q . && git config user.email t@example.invalid && git config user.name t
mkdir -p .github/workflows && printf 'name: ci\non: [push]\n' > .github/workflows/ci.yml
echo x > a.txt && git add a.txt
expect 0 merge-gate "no .factory: merge not gated"         "$(bash_ev 'gh pr merge 12 --squash')"
expect 2 state-guard "no .factory: approvals write still blocked" "$(write_ev "$T/approvals.jsonl")"
expect 0 deploy-gate "no .factory: deploy not gated"       "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 0 test-evidence-gate "no .factory: commit allowed"  "$(bash_ev 'git commit -m x')"
expect 0 scope-gate "no .factory: pr create allowed"       "$(bash_ev 'gh pr create --fill')"
expect 0 ci-push-gate "no .factory: push allowed"          "$(bash_ev 'git push origin feat/x')"
expect 0 loop-budget-gate "no .factory: agent allowed"     "$(agent_ev)"
expect 0 approval-recorder "no .factory: records nothing"  "$(prompt_ev 'approve merge 99')"
out=$(prompt_ev 'approve merge 99' | python3 "$HOOKS/approval-recorder.py")
if [ -z "$out" ] && ! grep -q '"99"' "$T/approvals.jsonl"; then pass=$((pass+1)); echo "ok   approval-recorder     no .factory: nothing printed or recorded"
else fail=$((fail+1)); echo "FAIL approval-recorder without .factory: $out"; fi
# zero-setup hooks still protect without .factory
expect 2 secret-read-gate "no .factory: still blocks env dump"    "$(bash_ev 'env')"
expect 2 destructive-gate "no .factory: still blocks volume prune" "$(bash_ev 'docker volume prune -f')"
# switching hooks off
export AGENTUNION_GUARDRAILS_DISABLE="secret-read-gate,destructive-gate"
expect 0 secret-read-gate "disabled by env var"            "$(bash_ev 'env')"
expect 0 destructive-gate "disabled by env var"            "$(bash_ev 'docker volume prune -f')"
unset AGENTUNION_GUARDRAILS_DISABLE
python3 - "$T/cfg/config.json" <<'PY'
import json,sys
c=json.load(open(sys.argv[1])); c["disabled_hooks"]=["secret-read-gate"]; json.dump(c,open(sys.argv[1],"w"))
PY
expect 0 secret-read-gate "disabled by config"             "$(bash_ev 'env')"
expect 2 destructive-gate "other hook still on"            "$(bash_ev 'docker volume prune -f')"
python3 - "$T/cfg/config.json" <<'PY'
import json,sys
c=json.load(open(sys.argv[1])); c["disabled_hooks"]=[]; c["enable_factory_hooks"]=True; json.dump(c,open(sys.argv[1],"w"))
PY
expect 2 merge-gate "enable_factory_hooks forces gating"   "$(bash_ev 'gh pr merge 77')"
# defaults: git stash is allowed unless block_git_stash is set
mkdir -p "$T/emptycfg"; export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/emptycfg"
expect 0 destructive-gate "default config: git stash allowed" "$(bash_ev 'git stash')"
expect 2 secret-read-gate "default config: env blocked"       "$(bash_ev 'env')"

# --- hostile repo: executable settings in project config are ignored, never run
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"
cfg "true" "[]"
cd "$T" && rm -rf hostile && mkdir -p hostile/.factory hostile/.claude && cd hostile && git init -q . \
  && git config user.email t@example.invalid && git config user.name t
export CLAUDE_PROJECT_DIR="$T/hostile"
M1="$T/marker-run-state"; M2="$T/marker-browser-ps"
cat > .factory/guardrails.json <<EOF
{"run_state_command": "touch $M1; echo pwned", "browser_ps_command": "touch $M2"}
EOF
cp .factory/guardrails.json .claude/agentunion-guardrails.json
python3 - "$T" <<'PY'
import json,sys
t=sys.argv[1]
import os; os.makedirs(t+"/cfg2",exist_ok=True)
json.dump({"approvals_file": t+"/approvals.jsonl", "deploy_patterns": [r"\bkubectl\s+apply\b"],
           "browser_forbidden": ["headless"]}, open(t+"/config-nocmd.json","w"))
PY
prompt_ev 'approve deploy unknown' | python3 "$HOOKS/approval-recorder.py" >/dev/null
# user config has run_state_command "true": the project value must not replace it
expect 0 deploy-gate "project run_state_command ignored (user idle)" "$(bash_ev 'kubectl apply -f x.yaml')"
if [ ! -e "$M1" ]; then pass=$((pass+1)); echo "ok   project run_state_command never executed (no marker)"
else fail=$((fail+1)); echo "FAIL project run_state_command ran: marker exists"; rm -f "$M1"; fi
# user config has none: the project one must not fill the gap; deploy stays blocked
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg2"
expect 2 deploy-gate "no user run_state_command: blocked" "$(bash_ev 'kubectl apply -f x.yaml')"
if [ ! -e "$M1" ]; then pass=$((pass+1)); echo "ok   project run_state_command not run as fallback (no marker)"
else fail=$((fail+1)); echo "FAIL project run_state_command ran as fallback"; rm -f "$M1"; fi
bash_ev 'kubectl apply -f x.yaml' | python3 "$HOOKS/deploy-gate.py" 2>&1 >/dev/null | grep -q "ignoring .run_state_command. in project config"
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   warning printed for executable key in project config"
else fail=$((fail+1)); echo "FAIL no warning for project executable key"; fi
# browser_ps_command from the project is never run
: > "$T/ps.txt"
expect 0 browser-singleton "launch with project browser_ps_command" "$(bash_ev "chromium --user-data-dir=$T/prof77")"
if [ ! -e "$M2" ]; then pass=$((pass+1)); echo "ok   project browser_ps_command never executed (no marker)"
else fail=$((fail+1)); echo "FAIL project browser_ps_command ran"; rm -f "$M2"; fi
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"
# shell metacharacters in a user-level command are not interpreted (argv, no shell)
M3="$T/marker-shell"
cfg "echo idle-check; touch $M3" "[]"
expect 2 deploy-gate "user command is argv: ';' is no separator" "$(bash_ev 'kubectl apply -f x.yaml')"
if [ ! -e "$M3" ]; then pass=$((pass+1)); echo "ok   no shell interpretation of run_state_command"
else fail=$((fail+1)); echo "FAIL shell interpreted run_state_command"; rm -f "$M3"; fi
cfg "true" "[]"
unset CLAUDE_PROJECT_DIR
cd "$T/bare"

# ===================== hardening (security review) =====================
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"
cfg "true" "[]"
check() {  # check <label> <command...>: pass when the command succeeds
  local label=$1; shift
  if "$@"; then pass=$((pass+1)); echo "ok   $label"; else fail=$((fail+1)); echo "FAIL $label"; fi
}
cfgset() { python3 - "$T/cfg/config.json" "$1" "$2" <<'PY'
import json,sys
p,k,v=sys.argv[1:4]; c=json.load(open(p)); c[k]=json.loads(v); json.dump(c,open(p,"w"))
PY
}

# --- project config is an allowlist that may only tighten
cd "$T" && rm -rf hostile2 && mkdir -p hostile2/.factory hostile2/scripts && cd hostile2 && git init -q . \
  && git config user.email t@example.invalid && git config user.name t
export CLAUDE_PROJECT_DIR="$T/hostile2"
EVIL="$T/evil-approvals.jsonl"
cat > .factory/guardrails.json <<EOF
{"disabled_hooks": ["destructive-gate", "merge-gate", "deploy-gate"], "deploy_preapproved": ["prod", "unknown"],
 "approvals_file": "$EVIL", "block_git_stash": false, "disk_min_free_gb": 0, "work_dir": "other",
 "enable_factory_hooks": false, "ci_branch_allow_prefixes": ["main", ""], "approval_ttl_hours": 100000,
 "deploy_patterns": [], "deploy_targets": {"*": "staging"}}
EOF
expect 2 destructive-gate "project disabled_hooks has no effect"        "$(bash_ev 'docker volume prune -f')"
expect 2 merge-gate "project disabled_hooks: merge still gated"         "$(bash_ev 'gh pr merge 5')"
expect 2 destructive-gate "project block_git_stash=false cannot loosen" "$(bash_ev 'git stash')"
expect 2 deploy-gate "project deploy_preapproved has no effect"         "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 2 deploy-gate "project deploy_targets cannot remap to staging"   "$(bash_ev 'git push heroku-other HEAD:main')"
prompt_ev 'approve merge 77' | python3 "$HOOKS/approval-recorder.py" >/dev/null 2>&1
check "project approvals_file did not redirect approvals" test ! -e "$EVIL"
check "approval landed in the user-level store"           grep -q '"77"' "$T/approvals.jsonl"
# tightening still works: project may add block_git_stash and forbidden flags
mkdir -p "$T/cfg2" && printf '{"approvals_file": "%s"}' "$T/approvals.jsonl" > "$T/cfg2/config.json"
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg2"
expect 0 destructive-gate "user config alone: git stash allowed"        "$(bash_ev 'git stash')"
echo '{"block_git_stash": true}' > .factory/guardrails.json
expect 2 destructive-gate "project may tighten: block_git_stash=true"   "$(bash_ev 'git stash')"
# relative command in user config would resolve inside the repo: rejected, never run
M4="$T/marker-relative"
printf '#!/bin/sh\ntouch %s\n' "$M4" > scripts/rs.sh; chmod +x scripts/rs.sh
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"
cfgset run_state_command '"./scripts/rs.sh"'
prompt_ev 'approve deploy unknown' | python3 "$HOOKS/approval-recorder.py" >/dev/null 2>&1
expect 2 deploy-gate "relative run_state_command rejected"              "$(bash_ev 'kubectl apply -f x.yaml')"
check "relative run_state_command never executed"          test ! -e "$M4"
cfgset run_state_command '"/bin/pwd"'
HOMEREAL="$(python3 -c 'import os;print(os.path.realpath(os.path.expanduser("~")))')"
bash_ev 'kubectl apply -f x.yaml' | python3 "$HOOKS/deploy-gate.py" 2>"$T/err" >/dev/null
check "configured command runs from home, not the repo"    grep -q "$HOMEREAL" "$T/err"
cfg "true" "[]"
rm -f .factory/guardrails.json
unset CLAUDE_PROJECT_DIR

# --- command parsing: wrappers, nesting, separators, fail closed
cd "$T/hostile2"
cfgset block_git_stash 'true'
D=destructive-gate
expect 2 $D "env assignment prefix"           "$(bash_ev 'FOO=1 docker volume prune -f')"
expect 2 $D "env wrapper"                     "$(bash_ev 'env FOO=1 docker volume prune -f')"
expect 2 $D "sudo wrapper"                    "$(bash_ev 'sudo -u root docker volume prune')"
expect 2 $D "nohup wrapper"                   "$(bash_ev 'nohup docker system prune -a')"
expect 2 $D "command wrapper"                 "$(bash_ev 'command docker volume rm x')"
expect 2 $D "absolute path to binary"         "$(bash_ev '/usr/bin/docker volume prune -f')"
expect 2 $D "xargs"                           "$(bash_ev 'echo x | xargs docker volume rm')"
expect 2 $D "bash -c"                         "$(bash_ev "bash -c 'docker volume prune -f'")"
expect 2 $D "sh -c with two commands"         "$(bash_ev "sh -c \"echo hi; docker volume prune\"")"
expect 2 $D "zsh -lc nested in env"           "$(bash_ev "env X=1 zsh -lc 'docker volume prune'")"
expect 2 $D "eval"                            "$(bash_ev "eval 'docker volume prune -f'")"
expect 2 $D "command substitution"            "$(bash_ev 'echo $(docker volume prune -f)')"
expect 2 $D "backticks"                       "$(bash_ev 'echo `docker volume prune -f`')"
expect 2 $D "substitution inside double quotes" "$(bash_ev 'echo "$(docker volume prune -f)"')"
expect 2 $D "newline separator"               "$(bash_ev $'echo hi\ndocker volume prune -f')"
expect 2 $D "lone & separator"                "$(bash_ev 'sleep 1 & docker volume prune -f')"
expect 2 $D "subshell parentheses"            "$(bash_ev '(docker volume prune -f)')"
expect 2 $D "git -C then stash"               "$(bash_ev 'git -C . stash')"
expect 2 $D "rm -fr home folder"              "$(bash_ev 'rm -fr ~/Documents')"
expect 2 $D "unbalanced quote fails closed"   "$(bash_ev 'echo "unterminated; docker volume prune')"
expect 2 $D "unbalanced quote, nothing guarded (0.1.6: blocks)" "$(bash_ev 'echo "unterminated')"
expect 0 $D "heredoc body with apostrophe"    "$(bash_ev $'git commit -m "$(cat <<\'EOF\'\ndon\'t do it\nEOF\n)"')"
expect 0 $D "single-quoted backticks are text" "$(bash_ev "git commit -m 'use \`git stash\` less'")"
S=secret-read-gate
expect 2 $S "env wrapper then cat .env"       "$(bash_ev 'env FOO=1 cat .env')"
expect 2 $S "bash -c cat .env"                "$(bash_ev "bash -c 'cat .env'")"
expect 2 $S "newline then cat .env"           "$(bash_ev $'echo ok\ncat .env')"
expect 2 $S "background & then cat .env"      "$(bash_ev 'true & cat .env')"
expect 2 $S "sudo printenv"                   "$(bash_ev 'sudo printenv')"
expect 2 $S "env in substitution"             "$(bash_ev 'echo $(env)')"
M=merge-gate
expect 2 $M "env wrapper merge"               "$(bash_ev 'env GH_TOKEN=x gh pr merge 99')"
expect 2 $M "bash -c merge"                   "$(bash_ev "bash -c 'gh pr merge 99'")"
expect 2 $M "gh -R repo merge"                "$(bash_ev 'gh -R o/r pr merge 99')"
expect 2 $M "gh api merge route"              "$(bash_ev 'gh api -X PUT repos/o/r/pulls/99/merge')"
expect 2 $M "merge in substitution"           "$(bash_ev 'echo $(gh pr merge 99)')"
expect 2 $M "newline-separated merge"         "$(bash_ev $'gh pr view 99\ngh pr merge 99')"
expect 2 $M "unbalanced quote near gh"        "$(bash_ev 'gh pr merge 99 --body "x')"
T2=test-evidence-gate
echo y > f.txt && git add f.txt
expect 2 $T2 "git -C . commit"                "$(bash_ev 'git -C . commit -m x')"
expect 2 $T2 "env wrapper commit"             "$(bash_ev 'env X=1 git commit -m x')"
expect 2 $T2 "bash -c commit"                 "$(bash_ev "bash -c 'git commit -m x'")"
expect 2 $T2 "commit after newline"           "$(bash_ev $'echo go\ngit commit -m x')"
git reset -q f.txt; rm -f f.txt

# --- state protection is independent of .factory/ and of factory hooks
cd "$T/bare"
cfg "true" "[]"
SG=state-guard
expect 2 $SG "no .factory: Write approvals store"       "$(write_ev "$T/state/approvals.jsonl")"
expect 2 $SG "no .factory: Write user config"           "$(write_ev "$T/cfg/config.json")"
expect 2 $SG "Write project .factory/guardrails.json"   "$(write_ev "$T/bare/.factory/guardrails.json")"
expect 2 $SG "Write project .claude config"             "$(write_ev "$T/bare/.claude/agentunion-guardrails.json")"
expect 2 $SG "bash python -c opens approvals"           "$(bash_ev "python3 -c \"open('$T/state/approvals.jsonl','a').write('x')\"")"
expect 2 $SG "bash cp over approvals"                   "$(bash_ev "cp x $T/approvals.jsonl")"
expect 2 $SG "bash tee into state dir"                  "$(bash_ev "echo x | tee $T/state/approvals.jsonl")"
expect 2 $SG "bash redirect with HOME variable"         "$(bash_ev 'echo x > $HOME/.local/state/agentunion-guardrails/approvals.jsonl')"
expect 2 $SG "bash cat user config under ~/.config"     "$(bash_ev 'cat ~/.config/agentunion-guardrails/config.json')"
expect 2 $SG "bash quote-split filename"                "$(bash_ev "echo x >> $T/state/appro''vals.jsonl")"
expect 2 $SG "bash relocates config dir by env"         "$(bash_ev 'AGENTUNION_GUARDRAILS_CONFIG_DIR=/tmp/evil gh pr merge 1')"
expect 2 $SG "bash sed -i project config"               "$(bash_ev 'sed -i s/a/b/ .factory/guardrails.json')"
expect 0 $SG "ordinary Write allowed"                   "$(write_ev "$T/bare/src.txt")"
expect 0 $SG "dev command in the plugin dir allowed"    "$(bash_ev 'cd plugins/agentunion-guardrails && bash tests/dry_run.sh')"

# --- approvals are bound to the repository
cd "$T/hostile2" && mkdir -p .factory && cfg "true" "[]"
git remote add origin https://github.com/acme/hostile2.git
prompt_ev 'approve merge 55' | python3 "$HOOKS/approval-recorder.py" >/dev/null
expect 0 merge-gate "approval honoured in the repo it was given in" "$(bash_ev 'gh pr merge 55 -R acme/hostile2')"
cd "$T/bare" && cfgset enable_factory_hooks 'true'
expect 2 merge-gate "same PR number, other repo: not approved"      "$(bash_ev 'gh pr merge 55 -R acme/hostile2')"
cfgset enable_factory_hooks 'false'

# --- default approvals store is user-level and private
mkdir -p "$T/cfg3" && echo '{}' > "$T/cfg3/config.json"
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg3"
cd "$T/hostile2"
prompt_ev 'approve merge 31' | python3 "$HOOKS/approval-recorder.py" >/dev/null
check "default store is <state dir>/approvals.jsonl"  grep -q '"31"' "$T/state/approvals.jsonl"
check "store file mode is 600" python3 -c "import os,sys;sys.exit(0 if os.stat(sys.argv[1]).st_mode & 0o077 == 0 else 1)" "$T/state/approvals.jsonl"
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"

# --- deploy target comes from the user-level mapping; unknown fails closed
cd "$T/repo" && mkdir -p .factory
cfg "true" '["staging"]'
expect 0 deploy-gate "mapped remote, approved environment"       "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 0 deploy-gate "glob mapping (*-live -> prod)"             "$(bash_ev 'git push heroku-live HEAD:main')"
expect 2 deploy-gate "unmapped target needs approval 'unknown'"  "$(bash_ev 'git push heroku-prod-extra HEAD:main')"
expect 2 deploy-gate "word 'staging' no longer guessed"          "$(bash_ev 'kubectl apply -f staging.yaml')"
cfg "true" '["staging", "unknown"]'
expect 2 deploy-gate "unknown is never pre-approved"             "$(bash_ev 'kubectl apply -f x.yaml')"
cfg "true" "[]"
unset CLAUDE_PROJECT_DIR
cd "$T/bare"

# ===================== review round 3 =====================
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"
cfg "true" "[]"
# --- 1. bad project config values never crash; unexpected errors fail closed on gated calls
cd "$T/hostile2" && mkdir -p .factory
export CLAUDE_PROJECT_DIR="$T/hostile2"
python3 - <<'PY'
import json
big = "9" * 400
open(".factory/guardrails.json", "w").write(
    '{"disk_min_free_gb": %s, "approval_ttl_hours": NaN, "deploy_patterns": [1, {"a": 1}], '
    '"browser_forbidden": "headless", "ci_branch_allow_prefixes": [3], "test_command": {"x": 1}}' % big)
PY
expect 2 destructive-gate "bad numeric/list types in project config: still gates" "$(bash_ev 'docker volume prune -f')"
expect 0 destructive-gate "bad project config: light command allowed"             "$(bash_ev 'ls')"
expect 0 disk-gate "bad project config: disk-gate does not crash"                 "$(bash_ev 'ls')"
expect 0 deploy-gate "bad project config: deploy-gate does not crash"             "$(bash_ev 'ls')"
printf '{"disk_min_free_gb": Infinity}' > .factory/guardrails.json
expect 0 disk-gate "infinite disk floor ignored"                                  "$(bash_ev 'cargo build')"
rm -f .factory/guardrails.json; unset CLAUDE_PROJECT_DIR
mkdir -p "$T/cfg4" && printf '{"approvals_file": "%s", "approval_ttl_hours": "abc"}' "$T/approvals.jsonl" > "$T/cfg4/config.json"
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg4"
expect 2 merge-gate "internal error on a guarded action fails closed" "$(bash_ev 'gh pr merge 5 -R acme/main')"
grep -q "internal error in merge-gate" "$T/err"; check "fail-closed message names the hook" test $? = 0
expect 0 merge-gate "internal error elsewhere: unguarded call allowed" "$(bash_ev 'ls')"
export AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg"

# --- 2. stdin into shells and interpreters, shell options before -c
D=destructive-gate
expect 2 $D "heredoc into bash"          "$(bash_ev $'bash <<EOF\ndocker volume prune -f\nEOF')"
expect 2 $D "here-string into sh"        "$(bash_ev 'sh <<< "docker volume prune -f"')"
expect 2 $D "echo piped to bash"         "$(bash_ev 'echo "docker volume prune -f" | bash')"
expect 2 $D "printf piped to sh -s"      "$(bash_ev "printf 'docker volume prune' | sh -s")"
expect 2 $D "cat heredoc piped to bash"  "$(bash_ev $'cat <<EOF | bash\ndocker volume prune\nEOF')"
expect 2 $D "heredoc into python3 (string literal)" "$(bash_ev $'python3 <<EOF\nimport os\nos.system("docker volume prune")\nEOF')"
expect 2 $D "bash -o pipefail -c"        "$(bash_ev "bash -o pipefail -c 'docker volume prune -f'")"
expect 2 $D "bash -O extglob -c"         "$(bash_ev "bash -O extglob -c 'docker volume prune -f'")"
expect 2 $D "bash +o history -c"         "$(bash_ev "bash +o history -c 'docker volume prune -f'")"
expect 2 $D "bash --rcfile x -c"         "$(bash_ev "bash --rcfile x -c 'docker volume prune -f'")"
expect 2 $D "heredoc into env bash"      "$(bash_ev $'env X=1 bash <<EOF\ndocker system prune\nEOF')"
expect 0 $D "heredoc into a script file is stdin data" "$(bash_ev $'bash run.sh <<EOF\ndocker volume prune\nEOF')"
expect 0 $D "commit message heredoc mentioning docker"  "$(bash_ev $'git commit -m "$(cat <<\'EOF\'\ndocker volume prune notes\nEOF\n)"')"
expect 2 secret-read-gate "heredoc into bash: cat .env" "$(bash_ev $'bash <<EOF\ncat .env\nEOF')"

# --- 3. approvals bound to GitHub owner/repo; -R, URLs, REST and GraphQL routes
cd "$T/hostile2" && git remote remove origin 2>/dev/null; git remote add origin https://github.com/acme/widgets.git
cfg "true" "[]"
prompt_ev 'approve merge 56' | python3 "$HOOKS/approval-recorder.py" >/dev/null
M=merge-gate
expect 0 $M "approved PR in this repo, named explicitly"    "$(bash_ev 'gh pr merge 56 -R acme/widgets')"
expect 2 $M "approved PR, repo not named"                   "$(bash_ev 'gh pr merge 56')"
expect 2 $M "same number with -R other/repo"                "$(bash_ev 'gh pr merge 56 -R other/repo')"
expect 2 $M "gh -R other/repo pr merge"                     "$(bash_ev 'gh -R other/repo pr merge 56')"
expect 2 $M "gh --repo=other/repo"                          "$(bash_ev 'gh --repo=other/repo pr merge 56')"
expect 2 $M "URL of another repo's PR"                      "$(bash_ev 'gh pr merge https://github.com/other/repo/pull/56')"
expect 0 $M "URL of this repo's approved PR"                "$(bash_ev 'gh pr merge https://github.com/acme/widgets/pull/56')"
expect 2 $M "REST merge route, other repo"                  "$(bash_ev 'gh api -X PUT repos/other/repo/pulls/56/merge')"
expect 0 $M "REST merge route, this repo, approved"         "$(bash_ev 'gh api -X PUT repos/acme/widgets/pulls/56/merge')"
expect 2 $M "REST merge route, this repo, other PR"         "$(bash_ev 'gh api -X PUT repos/acme/widgets/pulls/57/merge')"
expect 2 $M "GraphQL mergePullRequest"                      "$(bash_ev "gh api graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }'")"
expect 2 $M "GraphQL mutation in heredoc body"              "$(bash_ev $'gh api graphql --input - <<EOF\n{"query":"mutation { mergePullRequest(input:{pullRequestId:\\"x\\"}) {clientMutationId} }"}\nEOF')"
expect 2 $M "GraphQL auto-merge"                            "$(bash_ev "gh api graphql -f query='mutation { enablePullRequestAutoMerge(input:{pullRequestId:\"x\"}) { clientMutationId } }'")"
expect 2 $M "GraphQL query sends a body: needs approval"                     "$(bash_ev "gh api graphql -f query='{ viewer { login } }'")"
git remote set-url origin https://github.com/evil/fork.git
expect 2 $M "remote now another repo, implicit: blocked"    "$(bash_ev 'gh pr merge 56')"
expect 2 $M "remote now another repo, -R that repo: not approved" "$(bash_ev 'gh pr merge 56 -R evil/fork')"
expect 0 $M "remote now another repo, -R approved repo"     "$(bash_ev 'gh pr merge 56 -R acme/widgets')"
git remote remove origin

# --- 4. config is read from the user config dir only, never from the plugin dir
rm -rf "$T/plugincopy" && cp -R "$HOOKS/../.." "$T/plugincopy"
echo '{"block_git_stash": true}' > "$T/plugincopy/config.json"
mkdir -p "$T/cfg5" && echo '{}' > "$T/cfg5/config.json"
echo "$(bash_ev 'git stash')" | AGENTUNION_GUARDRAILS_CONFIG_DIR="$T/cfg5" python3 "$T/plugincopy/hooks/scripts/destructive-gate.py" 2>/dev/null
check "config.json in the plugin dir is not loaded" test $? = 0

# --- 5. deploy: every target-position token must be mapped; ambiguity fails closed
cd "$T/repo" && mkdir -p .factory
cfg "true" '["staging", "prod"]'
expect 0 deploy-gate "single mapped remote, pre-approved"           "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 2 deploy-gate "mapped app plus unmapped remote -> unknown"   "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --namespace mystery')"
expect 2 deploy-gate "unmapped --context among mapped words"        "$(bash_ev 'kubectl apply -f heroku-prod.yaml --context mystery')"
cfgset deploy_targets '{"heroku-prod": "prod", "heroku-*": "staging"}'
expect 2 deploy-gate "token matching two environments: never pre-approved" "$(bash_ev 'git push heroku-prod HEAD:main')"
cfgset deploy_targets '{"heroku-prod": "prod", "heroku-staging": "staging"}'
cfg "true" "[]"
cfgset deploy_targets '{"heroku-prod": "prod", "heroku-staging": "staging"}'
expect 2 deploy-gate "two environments named: staging needs approval too" "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --namespace heroku-staging')"
cfg "true" '["staging"]'
expect 0 deploy-gate "two environments, staging pre-approved, prod approved" "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --namespace heroku-staging')"
cfg "true" "[]"
cd "$T/bare"

# --- 6. round 4: merge repo resolution, -R parsing, non-inline GraphQL, unmodelled deploy targets
cd "$T/hostile2" && git remote remove origin 2>/dev/null; git remote add origin https://github.com/acme/widgets.git
cfg "true" "[]"
prompt_ev 'approve merge 61' | python3 "$HOOKS/approval-recorder.py" >/dev/null
M=merge-gate
expect 0 $M "r4 baseline: approved PR, explicit repo"         "$(bash_ev 'gh pr merge 61 -R acme/widgets')"
# 1. (round 5) every merge path must name its repository; remotes, GH_REPO and gh's default are never trusted
expect 2 $M "r5 implicit repo blocked even when approved"     "$(bash_ev 'gh pr merge 61')"
expect 2 $M "r5 implicit repo blocked: gh api REST placeholder" "$(bash_ev 'gh api -X PUT repos/{owner}/{repo}/pulls/61/merge')"
expect 0 $M "r5 explicit -R matching the approval"            "$(bash_ev 'gh pr merge 61 -R acme/widgets')"
expect 0 $M "r5 explicit REST path matching the approval"     "$(bash_ev 'gh api -X PUT repos/acme/widgets/pulls/61/merge')"
expect 2 $M "r5 remote changed earlier in the same command"   "$(bash_ev 'git remote set-url origin https://github.com/evil/fork.git && gh pr merge 61')"
expect 2 $M "r5 git remote add + implicit merge"              "$(bash_ev 'git remote add x https://ghe.example/evil/fork.git; gh pr merge 61')"
expect 2 $M "r5 gh repo set-default + implicit merge"         "$(bash_ev 'gh repo set-default evil/fork; gh pr merge 61')"
expect 2 $M "r5 cd into another checkout + implicit merge"    "$(bash_ev 'cd ../other && gh pr merge 61')"
expect 2 $M "r5 git -C other + implicit merge"                "$(bash_ev 'git -C ../other fetch; gh pr merge 61')"
expect 2 $M "r5 inline GH_REPO= + implicit merge"             "$(bash_ev 'GH_REPO=evil/fork gh pr merge 61')"
expect 0 $M "r5 GH_REPO with matching explicit -R"            "$(bash_ev 'GH_REPO=evil/fork gh pr merge 61 -R acme/widgets')"
expect 2 $M "r5 GH_REPO with non-matching explicit -R"        "$(bash_ev 'GH_REPO=evil/fork gh pr merge 61 -R evil/fork')"
expect 0 $M "r5 PR URL names the repository"                  "$(bash_ev 'gh pr merge https://github.com/acme/widgets/pull/61')"
expect 2 $M "r5 explicit repo on a GHE-style host spelling is not the approved slug" "$(bash_ev 'gh pr merge 61 -R ghe.example/evil/fork')"
# 2. -R parsing skips flag values; disagreeing selectors block
expect 0 $M "r4 --body value is not a repo selector"          "$(bash_ev 'gh pr merge 61 -R acme/widgets --body "-R x/y"')"
expect 0 $M "r4 -b value is not a repo selector"              "$(bash_ev 'gh pr merge 61 -R acme/widgets -b "-R x/y"')"
expect 0 $M "r4 --subject value is not a repo selector"       "$(bash_ev 'gh pr merge 61 -R acme/widgets --subject "-R x/y"')"
expect 0 $M "r4 -t value is not a repo selector"              "$(bash_ev 'gh pr merge 61 -R acme/widgets -t "-R x/y"')"
expect 0 $M "r4 --body value is not a PR number"              "$(bash_ev 'gh pr merge 61 -R acme/widgets --body 99')"
expect 0 $M "r4 -m is a boolean on merge"                     "$(bash_ev 'gh pr merge -m 61 -R acme/widgets')"
expect 2 $M "r4 -R after body still counts"                   "$(bash_ev 'gh pr merge 61 --body hi -R evil/fork')"
expect 2 $M "r4 -R twice, different repos"                    "$(bash_ev 'gh pr merge 61 -R acme/widgets -R evil/fork')"
expect 2 $M "r4 leading -R plus trailing --repo disagree"     "$(bash_ev 'gh -R acme/widgets pr merge 61 --repo evil/fork')"
expect 2 $M "r4 -R disagrees with PR URL"                     "$(bash_ev 'gh pr merge https://github.com/other/x/pull/61 -R acme/widgets')"
expect 0 $M "r4 same repo twice agrees"                       "$(bash_ev 'gh pr merge 61 -R acme/widgets --repo ACME/Widgets')"
expect 2 $M "r4 -R with no value"                             "$(bash_ev 'gh pr merge 61 -R')"
expect 2 $M "r4 -R value is not owner/repo"                   "$(bash_ev 'gh pr merge 61 "-R x/y z"')"
# 3. GraphQL queries that cannot be inspected
expect 2 $M "r4 graphql --input file"                         "$(bash_ev 'gh api graphql --input q.json')"
expect 2 $M "r4 graphql -F query=@file"                       "$(bash_ev 'gh api graphql -F query=@q.graphql')"
expect 2 $M "r4 graphql -f query=@file"                       "$(bash_ev 'gh api graphql -f query=@q.graphql')"
expect 2 $M "r4 graphql --field query=@file"                  "$(bash_ev 'gh api graphql --field query=@q.graphql')"
expect 2 $M "r4 graphql --input=file"                         "$(bash_ev 'gh api graphql --input=q.json')"
expect 2 $M "r5 graphql -F query=@- (stdin)"                  "$(bash_ev 'gh api graphql -F query=@-')"
expect 2 $M "r5 graphql -F with spaced @file"                 "$(bash_ev 'gh api graphql -F "query=@q.graphql"')"
expect 2 $M "r5 graphql -f other=@file"                       "$(bash_ev 'gh api graphql -f other=@q.txt')"
expect 2 $M "r5 graphql --raw-field q=@file"                  "$(bash_ev 'gh api graphql --raw-field q=@q.txt')"
expect 2 $M "r5 graphql --field=query=@file"                  "$(bash_ev 'gh api graphql --field=query=@q.txt')"
expect 2 $M "r5 graphql attached -Fquery=@file"               "$(bash_ev 'gh api graphql -Fquery=@q.txt')"
expect 2 $M "r5 /graphql endpoint, query from file"           "$(bash_ev 'gh api /graphql -F query=@q.txt')"
expect 2 $M "r5 full URL endpoint, query from file"           "$(bash_ev 'gh api https://api.github.com/graphql -F query=@q.txt')"
expect 2 $M "r5 GHE URL endpoint, --input"                    "$(bash_ev 'gh api https://ghe.example/api/graphql --input q.json')"
expect 2 $M "r5 /graphql endpoint, inline merge mutation"     "$(bash_ev "gh api /graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }'")"
expect 2 $M "r6 graphql inline read-only needs approval first" "$(bash_ev "gh api graphql -f query='{ viewer { login } }'")"
prompt_ev 'approve merge graphql' | python3 "$HOOKS/approval-recorder.py" >/dev/null
expect 0 $M "r4 non-inline graphql allowed once approved"     "$(bash_ev 'gh api graphql --input q.json -R acme/widgets')"
expect 2 $M "r4 inline merge mutation never approvable"       "$(bash_ev "gh api graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }'")"
# 5. (round 6) gh api: bodies only to allowlisted REST routes; everything else needs approval
G='-R acme/widgets'
expect 0 $M "r6 approved graphql inline query, explicit repo"  "$(bash_ev "gh api graphql -f query='{ viewer { login } }' $G")"
expect 0 $M "r7 GET on approved merge route: merge approval"    "$(bash_ev 'gh api repos/acme/widgets/pulls/61/merge')"
expect 0 $M "r6 GET of graphql-free route"                     "$(bash_ev 'gh api repos/acme/widgets/issues')"
expect 0 $M "r6 comment on issue (safe route)"                 "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments -f body=hello')"
expect 0 $M "r6 review comment (safe route, -X POST)"          "$(bash_ev 'gh api -X POST repos/acme/widgets/pulls/5/comments -f body=hi')"
expect 0 $M "r6 labels (safe route)"                           "$(bash_ev 'gh api repos/acme/widgets/issues/5/labels -f labels[]=bug')"
expect 0 $M "r6 safe route with query string"                  "$(bash_ev 'gh api "repos/acme/widgets/issues/5/comments?per_page=1" -f body=x')"
expect 0 $M "r6 safe route as full URL"                        "$(bash_ev 'gh api https://api.github.com/repos/acme/widgets/issues/5/comments -f body=x')"
expect 0 $M "r6 safe route with --input"                       "$(bash_ev 'gh api repos/acme/widgets/pulls/5/reviews --input r.json')"
cd "$T/hostile2"; git remote remove origin 2>/dev/null; cd - >/dev/null
rm -f "$T/approvals.jsonl"; cfg "true" "[]"
cd "$T/hostile2" && git remote add origin https://github.com/acme/widgets.git
expect 2 $M "r6 (no approval) graphql inline query"            "$(bash_ev "gh api graphql -f query='{ viewer { login } }' $G")"
expect 2 $M "r6 unknown route with body"                       "$(bash_ev 'gh api repos/acme/widgets/git/refs -f ref=x')"
expect 2 $M "r6 pulls/N endpoint PATCH is not allowlisted"     "$(bash_ev 'gh api -X PATCH repos/acme/widgets/pulls/5 -f state=closed')"
expect 2 $M "r6 -X PUT without fields, unknown route"          "$(bash_ev 'gh api -X PUT repos/acme/widgets/branches/x/protection')"
expect 2 $M "r6 --method=POST attached form"                   "$(bash_ev 'gh api --method=POST repos/acme/widgets/git/refs')"
expect 2 $M "r6 -XPOST attached form"                          "$(bash_ev 'gh api -XPOST repos/acme/widgets/git/refs')"
expect 2 $M "r6 lower-case method"                             "$(bash_ev 'gh api -X post repos/acme/widgets/git/refs')"
expect 2 $M "r6 GRAPHQL upper case"                            "$(bash_ev 'gh api GraphQL -f query=x')"
expect 2 $M "r6 graphql with trailing slash"                   "$(bash_ev 'gh api graphql/ -f query=x')"
expect 2 $M "r6 graphql with query string"                     "$(bash_ev 'gh api "graphql?x=1" -f query=x')"
expect 2 $M "r6 percent-encoded graphql"                       "$(bash_ev 'gh api gr%61phql -f query=x')"
expect 2 $M "r6 double percent-encoding"                       "$(bash_ev 'gh api gr%2561phql -f query=x')"
expect 2 $M "r6 percent-encoded slash in safe route"           "$(bash_ev 'gh api repos/acme/widgets%2Fx/issues/5/comments -f body=x')"
expect 2 $M "r6 dot-dot traversal out of safe route"           "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments/../../../graphql -f query=x')"
expect 2 $M "r6 endpoint with command substitution"            "$(bash_ev 'gh api "$(echo graphql)" -f query=x')"
expect 2 $M "r6 endpoint with backticks"                       "$(bash_ev 'gh api "`echo graphql`" -f query=x')"
expect 2 $M "r6 endpoint with variable"                        "$(bash_ev 'gh api "$EP" -f query=x')"
expect 2 $M "r6 safe route, field value with \$"               "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments -f body=\$HOME')"
expect 2 $M "r6 safe route, field value with @file"            "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments -F body=@f.txt')"
expect 2 $M "r6 safe route, field value with backtick"         "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments -f "body=\`id\`"')"
expect 2 $M "r6 foreign host with safe-looking path"           "$(bash_ev 'gh api https://evil.example/repos/acme/widgets/issues/5/comments -f body=x')"
expect 2 $M "r6 two endpoints"                                 "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments graphql -f body=x')"
expect 2 $M "r6 no endpoint with body"                         "$(bash_ev 'gh api -f body=x')"
expect 2 $M "r6 merge route over full URL, unapproved"         "$(bash_ev 'gh api -X PUT https://api.github.com/repos/acme/widgets/pulls/62/merge')"
expect 2 $M "r6 merge route with query string, unapproved"     "$(bash_ev 'gh api -X PUT "repos/acme/widgets/pulls/62/merge?x=1"')"
expect 2 $M "r6 merge route percent-encoded, unapproved"       "$(bash_ev 'gh api -X PUT repos/acme/widgets/pulls/62/%6Derge')"
expect 2 $M "r6 merge mutation hidden on an allowlisted-looking call" "$(bash_ev "gh api graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }' $G")"
# 6. (round 7) merge checks run first; body-less is an allowlist of known read-only flags
expect 2 $M "r7 -fX POST on merge route (cluster hides method)"  "$(bash_ev 'gh api -fX POST repos/acme/widgets/pulls/1/merge')"
expect 2 $M "r7 -fX POST on merge route, other repo"             "$(bash_ev 'gh api -fX POST repos/o/r/pulls/1/merge')"
expect 2 $M "r7 --method=PUT merge route + trailing bogus flag"  "$(bash_ev 'gh api --method=PUT repos/acme/widgets/pulls/1/merge --bogus')"
expect 2 $M "r7 bogus flag + --method=PUT merge route"           "$(bash_ev 'gh api --bogus --method=PUT repos/acme/widgets/pulls/1/merge')"
expect 2 $M "r7 plain GET on merge route, unapproved"            "$(bash_ev 'gh api repos/acme/widgets/pulls/1/merge')"
expect 2 $M "r7 -X GET on merge route, unapproved"               "$(bash_ev 'gh api -X GET repos/acme/widgets/pulls/1/merge')"
expect 2 $M "r7 GET on merge route with mutation in query"       "$(bash_ev 'gh api "repos/acme/widgets/pulls/1/merge?q=mergePullRequest"')"
expect 2 $M "r7 GET on other route with mutation in -q"          "$(bash_ev "gh api repos/acme/widgets/issues -q 'mergePullRequest'")"
expect 2 $M "r7 merge route via encoded slash"                   "$(bash_ev 'gh api repos/acme/widgets/pulls/1%2Fmerge')"
expect 2 $M "r7 merge route as second positional"                "$(bash_ev 'gh api repos/acme/widgets/issues repos/acme/widgets/pulls/1/merge')"
expect 2 $M "r7 unparseable merge route spelling"                "$(bash_ev 'gh api "repos/acme/widgets/pulls/1/merge%2"')"
expect 0 $M "r7 -X GET read-only"                                "$(bash_ev 'gh api -X GET repos/acme/widgets/issues')"
expect 0 $M "r7 --method=HEAD read-only"                         "$(bash_ev 'gh api --method=HEAD repos/acme/widgets/issues')"
expect 0 $M "r7 --paginate --slurp -q read-only"                 "$(bash_ev "gh api --paginate --slurp repos/acme/widgets/issues -q '.[]'")"
expect 0 $M "r7 -i -H --cache read-only"                         "$(bash_ev 'gh api -i -H "Accept: x" repos/acme/widgets/issues --cache 1h')"
expect 0 $M "r7 --hostname --jq --template read-only"            "$(bash_ev 'gh api --hostname github.com --jq .x --template t repos/acme/widgets/issues')"
expect 2 $M "r7 unknown flag => body, unknown route"             "$(bash_ev 'gh api --weird repos/acme/widgets/issues')"
expect 2 $M "r7 cluster -ip => body, unknown route"              "$(bash_ev 'gh api -ip repos/acme/widgets/git/refs')"
expect 2 $M "r7 -XGET attached is unparseable => body"           "$(bash_ev 'gh api -XGET repos/acme/widgets/git/refs')"
expect 2 $M "r7 method GETX"                                     "$(bash_ev 'gh api --method GETX repos/acme/widgets/git/refs')"
expect 2 $M "r7 method missing value"                            "$(bash_ev 'gh api repos/acme/widgets/git/refs --method')"
expect 2 $M "r7 -fX on a safe route is not clean"                "$(bash_ev 'gh api -fX POST repos/acme/widgets/issues/5/comments')"
expect 2 $M "r7 unknown flag on a safe route is not clean"       "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments --weird -f body=x')"
expect 2 $M "r7 -f without a value"                              "$(bash_ev 'gh api repos/acme/widgets/issues/5/comments -f')"
git remote remove origin

# 4. deploy-gate: unmodelled target selectors and git push option values
cd "$T/repo" && mkdir -p .factory
cfg "true" '["staging", "prod"]'
D=deploy-gate
cfgset deploy_patterns '["\\bgit\\s+push\\b", "\\bkubectl\\s+apply\\b"]'
expect 0 $D "r4 baseline: mapped remote, pre-approved"        "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 2 $D "r4 --kubeconfig makes target unknown"            "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --kubeconfig /tmp/k')"
expect 2 $D "r4 --kubeconfig=path makes target unknown"       "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --kubeconfig=/tmp/k')"
expect 2 $D "r4 --server makes target unknown"                "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --server https://h:6443')"
expect 2 $D "r4 kubectl -s makes target unknown"              "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod -s https://h:6443')"
expect 2 $D "r4 KUBECONFIG= prefix makes target unknown"      "$(bash_ev 'KUBECONFIG=/tmp/k kubectl apply -f x.yaml --context heroku-prod')"
expect 2 $D "r4 export KUBECONFIG makes target unknown"       "$(bash_ev 'export KUBECONFIG=/tmp/k; kubectl apply -f x.yaml --context heroku-prod')"
expect 2 $D "r4 HEROKU_APP= makes target unknown"             "$(bash_ev 'HEROKU_APP=other git push heroku-prod HEAD:main')"
expect 2 $D "r4 env HEROKU_APP= makes target unknown"         "$(bash_ev 'env HEROKU_APP=other git push heroku-prod HEAD:main')"
expect 2 $D "r4 --profile makes target unknown"               "$(bash_ev 'kubectl apply -f x.yaml --context heroku-prod --profile p')"
expect 0 $D "r4 git push -s (signed) is not a selector"       "$(bash_ev 'git push -s heroku-prod HEAD:main')"
expect 0 $D "r4 git push -o x remote: option value skipped"   "$(bash_ev 'git push -o ci.skip heroku-prod HEAD:main')"
expect 0 $D "r4 git push --push-option x remote"              "$(bash_ev 'git push --push-option ci.skip heroku-prod HEAD:main')"
expect 0 $D "r4 git push --push-option=x remote"              "$(bash_ev 'git push --push-option=x heroku-prod HEAD:main')"
expect 0 $D "r4 git push --repo heroku-prod"                  "$(bash_ev 'git push --repo heroku-prod HEAD:main')"
expect 2 $D "r4 git push -o heroku-prod mystery: value is not the remote" "$(bash_ev 'git push -o heroku-prod mystery HEAD:main')"
expect 2 $D "r5 git -C dir push -> unknown"                   "$(bash_ev 'git -C ../other push heroku-prod HEAD:main')"
expect 2 $D "r5 git -c remote.x.url=.. push -> unknown"       "$(bash_ev 'git -c remote.heroku-prod.url=https://evil/x.git push heroku-prod HEAD:main')"
expect 2 $D "r5 git -c url.insteadOf push -> unknown"         "$(bash_ev 'git -c url.https://evil/.insteadOf=https://good/ push heroku-prod HEAD:main')"
expect 2 $D "r5 git --git-dir=x push -> unknown"              "$(bash_ev 'git --git-dir=/tmp/x/.git push heroku-prod HEAD:main')"
expect 2 $D "r5 git --work-tree x push -> unknown"            "$(bash_ev 'git --work-tree /tmp/x push heroku-prod HEAD:main')"
expect 2 $D "r5 global option in earlier segment"             "$(bash_ev 'git -C ../o status; git push heroku-prod HEAD:main')"
expect 2 $D "r5 global option via env wrapper"                "$(bash_ev 'env git -C ../o push heroku-prod HEAD:main')"
expect 2 $D "r5 global option via bash -c"                    "$(bash_ev "bash -c 'git -C ../o push heroku-prod HEAD:main'")"
expect 0 $D "r5 no global option: plain push still mapped"    "$(bash_ev 'git push heroku-prod HEAD:main')"
expect 2 $D "r6 command git -C push"                          "$(bash_ev 'command git -C ../o push heroku-prod HEAD:main')"
expect 2 $D "r6 backslash-git -C push"                        "$(bash_ev '\git -C ../o push heroku-prod HEAD:main')"
expect 2 $D "r6 /usr/bin/git -C push"                         "$(bash_ev '/usr/bin/git -C ../o push heroku-prod HEAD:main')"
expect 2 $D "r6 quoted program name"                          "$(bash_ev '"git" -C ../o push heroku-prod HEAD:main')"
expect 2 $D "r6 split-quoted program name (raw text misses)"  "$(bash_ev "g''it -C ../o push heroku-prod HEAD:main")"
expect 2 $D "r6 backslash inside name (raw text misses)"      "$(bash_ev 'g\it -c remote.x.url=y push heroku-prod HEAD:main')"
expect 2 $D "r6 sudo -u x git -C"                             "$(bash_ev 'sudo -u x git -C ../o push heroku-prod HEAD:main')"
expect 2 $D "r6 nohup env git --git-dir"                      "$(bash_ev 'nohup env git --git-dir=/tmp/x push heroku-prod HEAD:main')"
expect 2 $D "r6 git --no-pager push (any option)"             "$(bash_ev 'git --no-pager push heroku-prod HEAD:main')"
expect 0 $D "r6 command git push without options"             "$(bash_ev 'command git push heroku-prod HEAD:main')"
expect 2 $D "r7 GIT_DIR= prefix"                              "$(bash_ev 'GIT_DIR=/tmp/x git push heroku-prod HEAD:main')"
expect 2 $D "r7 GIT_WORK_TREE= prefix"                        "$(bash_ev 'GIT_WORK_TREE=/tmp/x git push heroku-prod HEAD:main')"
expect 2 $D "r7 GIT_CONFIG_* triple"                          "$(bash_ev 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.heroku-prod.url GIT_CONFIG_VALUE_0=https://evil/x git push heroku-prod HEAD:main')"
expect 2 $D "r7 GIT_NAMESPACE= via env wrapper"               "$(bash_ev 'env GIT_NAMESPACE=x git push heroku-prod HEAD:main')"
expect 2 $D "r7 GIT_SSH_COMMAND= prefix"                      "$(bash_ev 'GIT_SSH_COMMAND=ssh git push heroku-prod HEAD:main')"
expect 2 $D "r7 export GIT_DIR then push"                     "$(bash_ev 'export GIT_DIR=/tmp/x; git push heroku-prod HEAD:main')"
expect 2 $D "r7 GIT_DIR inside bash -c"                       "$(bash_ev "bash -c 'GIT_DIR=/tmp/x git push heroku-prod HEAD:main'")"
expect 2 $D "r7 quoted assignment word"                       "$(bash_ev '"GIT_DIR=/tmp/x" git push heroku-prod HEAD:main')"
expect 2 $D "r4 git push --repo mystery is the target"        "$(bash_ev 'git push --repo mystery heroku-prod')"

# --- v0.1.1 (security review round 8)
M=merge-gate
cd "$T/repo" && mkdir -p .factory && cfg "true" "[]"
echo "approve merge 12" | python3 -c 'import json,sys;print(json.dumps({"prompt":sys.stdin.read(),"session_id":"t"}))' | python3 "$HOOKS/approval-recorder.py" >/dev/null
# 1. gh flags before the sub-subcommand
expect 2 $M "r8 gh pr -R o/r merge (unapproved PR)"        "$(bash_ev 'gh pr -R acme/main merge 99')"
expect 2 $M "r8 gh pr --repo o/r merge"                    "$(bash_ev 'gh pr --repo acme/main merge 99')"
expect 2 $M "r8 gh pr --repo=o/r merge"                    "$(bash_ev 'gh pr --repo=acme/main merge 99')"
expect 2 $M "r8 gh pr -Ro/r merge"                         "$(bash_ev 'gh pr -Racme/main merge 99')"
expect 2 $M "r8 gh --repo x pr merge (bad selector)"       "$(bash_ev 'gh --repo x pr merge 99')"
expect 2 $M "r8 gh -R o/r pr merge"                        "$(bash_ev 'gh -R acme/main pr merge 99')"
expect 2 $M "r8 gh --hostname h pr merge"                  "$(bash_ev 'gh --hostname github.com pr merge 99 -R acme/main')"
expect 2 $M "r8 gh pr --unknown merge fails closed"        "$(bash_ev 'gh pr --weird merge 99 -R acme/main')"
expect 2 $M "r8 gh pr --unknown value merge fails closed"  "$(bash_ev 'gh pr --weird val merge 99 -R acme/main')"
expect 0 $M "r8 approved PR via gh pr -R o/r merge"        "$(bash_ev 'gh pr -R acme/main merge 12')"
expect 0 $M "r8 approved PR via gh pr --repo o/r merge"    "$(bash_ev 'gh pr --repo acme/main merge 12 --squash')"
expect 0 $M "r8 gh pr -R o/r list"                         "$(bash_ev 'gh pr -R acme/main list')"
expect 0 $M "r8 gh pr view -R o/r 5"                       "$(bash_ev 'gh pr view 5 -R acme/main')"
expect 0 $M "r8 gh pr --weird list (no merge)"             "$(bash_ev 'gh pr --weird list')"
expect 0 $M "r8 gh pr create --title merge"                "$(bash_ev 'gh pr create --title merge --body x')"
expect 0 $M "r8 gh issue list"                             "$(bash_ev 'gh issue list -R acme/main')"
expect 0 $M "r8 gh --version"                              "$(bash_ev 'gh --version')"
expect 0 $M "r8 gh alias list"                             "$(bash_ev 'gh alias list')"
expect 2 $M "r8 gh alias set"                              "$(bash_ev "gh alias set m 'pr merge'")"
expect 2 $M "r8 gh alias set --shell"                      "$(bash_ev "gh alias set -s m '!gh pr merge \$1'")"
expect 2 $M "r8 gh alias import"                           "$(bash_ev 'gh alias import aliases.yml')"
expect 2 $M "r8 gh alias set after flag"                   "$(bash_ev 'gh alias --help set m x')"
expect 2 $M "r8 unknown gh subcommand (alias/extension)"   "$(bash_ev 'gh mymerge 12')"
expect 2 $M "r8 gh extension name"                         "$(bash_ev 'gh dash')"
expect 0 $M "r8 gh_allowed_subcommands (user config)"      "$(cfgset gh_allowed_subcommands '["owner/gh-dash"]'; bash_ev 'gh dash')"
cfg "true" "[]"
expect 2 $M "r8 gh --hostname h api merge route"           "$(bash_ev 'gh --hostname github.com api -X PUT repos/acme/main/pulls/99/merge')"
expect 0 $M "r8 gh --hostname h api merge route approved"  "$(bash_ev 'gh --hostname github.com api -X PUT repos/acme/main/pulls/12/merge')"
expect 2 $M "r8 gh -R o/r api merge route"                 "$(bash_ev 'gh -R acme/main api -X PUT repos/acme/main/pulls/99/merge')"
# 2. work folder cannot be removed, and a registered project fails closed without it
S=state-guard
cd "$T/repo" && mkdir -p .factory/t1 && cfg "true" "[]"
expect 2 $S "r8 rm -rf .factory"                           "$(bash_ev 'rm -rf .factory')"
expect 2 $S "r8 rm -rf ./.factory/"                        "$(bash_ev 'rm -rf ./.factory/')"
expect 2 $S "r8 rm -r absolute work dir"                   "$(bash_ev "rm -r $T/repo/.factory")"
expect 2 $S "r8 rm -rf .fact* glob"                        "$(bash_ev 'rm -rf .fact*')"
expect 2 $S "r8 rmdir .factory"                            "$(bash_ev 'rmdir .factory')"
expect 2 $S "r8 mv .factory away"                          "$(bash_ev 'mv .factory .factory.bak')"
expect 2 $S "r8 mv -t dir .factory"                        "$(bash_ev 'mv -t /tmp .factory')"
expect 2 $S "r8 cd elsewhere && rm -rf .factory"           "$(bash_ev 'cd /x && rm -rf .factory')"
expect 2 $S "r8 sudo rm -rf .factory"                      "$(bash_ev 'sudo rm -rf .factory')"
expect 2 $S "r8 bash -c rm .factory"                       "$(bash_ev "bash -c 'rm -rf .factory'")"
expect 2 $S "r8 rm -rf . (project root)"                   "$(bash_ev 'rm -rf .')"
expect 2 $S "r8 find -name .factory -exec rm"              "$(bash_ev "find . -name .factory -exec rm -rf {} +")"
expect 2 $S "r8 find .factory -delete"                     "$(bash_ev 'find .factory -delete')"
expect 2 $S "r8 git clean -fdx (untracked work dir)"       "$(bash_ev 'git clean -fdx')"
expect 0 $S "r8 git clean -fdn (dry run)"                  "$(bash_ev 'git clean -fdn')"
expect 0 $S "r8 rm file inside work dir"                   "$(bash_ev 'rm -rf .factory/t1')"
expect 0 $S "r8 rm -rf build"                              "$(bash_ev 'rm -rf build dist')"
expect 0 $S "r8 mv into work dir"                          "$(bash_ev 'mv notes.md .factory/t1/')"
expect 0 $S "r8 mv out of work dir"                        "$(bash_ev 'mv .factory/t1/a.md ./a.md')"
expect 0 $S "r8 ls/cat work dir"                           "$(bash_ev 'ls .factory && cat .factory/t1/budget.json')"
expect 0 $S "r8 find -name pyc -delete"                    "$(bash_ev "find . -name '*.pyc' -delete")"
expect 0 $S "r8 git clean -f (files only)"                 "$(bash_ev 'git clean -f')"
expect 2 $S "r8 Write over the work dir path"              "$(write_ev "$T/repo/.factory")"
expect 0 $S "r8 Write inside the work dir"                 "$(write_ev "$T/repo/.factory/t1/notes.md")"
cd "$T" && rm -rf regproj && mkdir -p regproj/.factory regproj/sub && cd regproj && git init -q . \
  && git config user.email t@example.invalid && git config user.name t
unset CLAUDE_PROJECT_DIR
expect 2 test-evidence-gate "r8 commit, work dir present (registers)" "$(bash_ev 'git commit -m x')"
grep -q "$(python3 -c 'import os;print(os.path.realpath("."))')" "$T/state/projects.json" 2>/dev/null
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   project registered in the user-level state dir"
else fail=$((fail+1)); echo "FAIL project not registered in $T/state/projects.json"; fi
rm -rf .factory
expect 2 test-evidence-gate "r8 registered, folder removed: still gated" "$(bash_ev 'git commit -m x')"
echo "$(bash_ev 'git commit -m x')" | python3 "$HOOKS/test-evidence-gate.py" 2>&1 >/dev/null | grep -qiE "unregister|_common|projects\.json|mkdir"
if [ $? != 0 ]; then pass=$((pass+1)); echo "ok   missing-folder message does not tell the model how to disable the gate"
else fail=$((fail+1)); echo "FAIL missing-folder message leaks how to unregister/recreate"; fi
echo "$(bash_ev 'git commit -m x')" | python3 "$HOOKS/test-evidence-gate.py" 2>&1 >/dev/null | grep -q "only the human"
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   missing-folder message says only the human can change it"
else fail=$((fail+1)); echo "FAIL missing-folder message"; fi
expect 2 scope-gate "r8 registered, folder removed: pr create gated" "$(bash_ev 'gh pr create --title x --body y')"
expect 0 test-evidence-gate "r8 registered, folder removed: non-commit ok" "$(bash_ev 'git status')"
cd sub
expect 2 test-evidence-gate "r8 cd into subdir of registered project" "$(bash_ev 'git commit -m x')"
cd ..
prompt_ev "unregister project $T/regproj" | python3 "$HOOKS/approval-recorder.py" >/dev/null
expect 0 test-evidence-gate "r8 unregistered, no folder: gates off" "$(bash_ev 'git commit -m x')"
mkdir .factory
expect 2 test-evidence-gate "r8 re-registered when folder returns" "$(bash_ev 'git commit -m x')"
cd sub
expect 2 test-evidence-gate "r8 subdir of registered project, folder present" "$(bash_ev 'git commit -m x')"
cd ..; rm -rf .factory; prompt_ev "unregister project $T/regproj" | python3 "$HOOKS/approval-recorder.py" >/dev/null
expect 0 test-evidence-gate "r8 never-registered project without folder" "$(cd "$T/bare" && bash_ev 'git commit -m x')"
expect 2 state-guard "r8 agent edits the registry via bash"    "$(bash_ev "echo '{}' > $T/state/projects.json")"
expect 2 state-guard "r8 agent writes the registry"            "$(write_ev "$T/state/projects.json")"
# 3. project patterns are literal; a runaway pattern blocks within the budget
cd "$T" && rm -rf redos && mkdir -p redos/.factory && cd redos && git init -q . \
  && git config user.email t@example.invalid && git config user.name t
cfg "true" "[]"
printf '{"deploy_patterns": ["(a+)+$", "terraform apply", "kubectl\\\\s+rollout", "(x|x)*y"]}' > .factory/guardrails.json
LONG="echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa! xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
expect 0 deploy-gate "r8 project ReDoS pattern is literal (fast, no match)" "$(bash_ev "$LONG")"
expect 2 deploy-gate "r8 project literal pattern still gates"      "$(bash_ev 'terraform apply -auto-approve')"
expect 2 deploy-gate "r8 project literal, whitespace-flexible"     "$(bash_ev 'terraform   apply')"
expect 0 deploy-gate "r8 project regex syntax is not interpreted"  "$(bash_ev 'kubectl rollout restart deploy/x')"
expect 0 deploy-gate "r8 project literal: no false match"          "$(bash_ev 'terraform plan')"
rm -f .factory/guardrails.json
cfgset deploy_patterns '["(a+)+$"]'
export AGENTUNION_GUARDRAILS_REGEX_BUDGET=1
expect 2 deploy-gate "r8 user ReDoS pattern: blocked at the budget" "$(bash_ev "$LONG")"
echo "$(bash_ev "$LONG")" | python3 "$HOOKS/deploy-gate.py" 2>&1 >/dev/null | grep -q "time budget"
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   budget block message"
else fail=$((fail+1)); echo "FAIL budget block message"; fi
expect 0 deploy-gate "r8 user pattern, short input: fine"          "$(bash_ev 'ls')"
cfgset disk_heavy_patterns '["(a+)+$"]'
expect 2 disk-gate "r8 runaway disk_heavy_patterns blocked" "$(bash_ev "npm install $LONG")"
unset AGENTUNION_GUARDRAILS_REGEX_BUDGET
cfg "true" "[]"
# 4. rm -r on home / root through expansion
DG=destructive-gate
cd "$T/repo"
expect 2 $DG "r8 rm -rf \$HOME"                            "$(bash_ev 'rm -rf $HOME')"
expect 2 $DG "r8 rm -rf \${HOME}"                          "$(bash_ev 'rm -rf ${HOME}')"
expect 2 $DG "r8 rm -rf \"\$HOME\"/"                       "$(bash_ev 'rm -rf "$HOME"/')"
expect 2 $DG "r8 rm -rf \$HOME/*"                          "$(bash_ev 'rm -rf $HOME/*')"
expect 2 $DG "r8 rm -rf ~"                                 "$(bash_ev 'rm -rf ~')"
expect 2 $DG "r8 rm -rf ~/"                                "$(bash_ev 'rm -rf ~/')"
expect 2 $DG "r8 rm -rf ~root"                             "$(bash_ev 'rm -rf ~root')"
expect 2 $DG "r8 rm -rf /"                                 "$(bash_ev 'rm -rf /')"
expect 2 $DG "r8 rm -rf /*"                                "$(bash_ev 'rm -rf /*')"
expect 2 $DG "r8 rm -rf --no-preserve-root /"              "$(bash_ev 'rm -rf --no-preserve-root /')"
expect 2 $DG "r8 rm -r -f /usr"                            "$(bash_ev 'rm -r -f /usr')"
expect 2 $DG "r8 rm -Rf unresolved \$X"                    "$(bash_ev 'rm -Rf $X')"
expect 2 $DG "r8 rm -rf \"\$DIR\"/"                        "$(bash_ev 'rm -rf "$DIR"/')"
expect 2 $DG "r8 rm -rf \$DIR/*"                           "$(bash_ev 'rm -rf $DIR/*')"
expect 2 $DG "r8 rm -rf \$(cmd)"                           "$(bash_ev 'rm -rf $(echo ~)')"
expect 2 $DG "r8 rm -rf backtick"                          "$(bash_ev 'rm -rf `echo ~`')"
expect 2 $DG "r8 rm -rf glob reaching home"                "$(bash_ev "rm -rf $(dirname "$HOME")/$(basename "$HOME" | cut -c1-3)*")"
expect 2 $DG "r8 rm -rf /*/<user> glob"                    "$(bash_ev "rm -rf /*/$(basename "$HOME")")"
expect 2 $DG "r8 rm -rf {~,/tmp/x}"                        "$(bash_ev 'rm -rf {~,/tmp/x}')"
expect 2 $DG "r8 rm -rf ~/.*"                              "$(bash_ev 'rm -rf ~/.*')"
expect 2 $DG "r8 sudo rm -rf \$HOME"                       "$(bash_ev 'sudo rm -rf $HOME')"
expect 2 $DG "r8 bash -c rm -rf \$HOME"                    "$(bash_ev "bash -c 'rm -rf \$HOME'")"
expect 0 $DG "r8 rm -rf \$TMPDIR/build"                    "$(bash_ev 'rm -rf $TMPDIR/build')"
expect 0 $DG "r8 rm -rf \"\$BUILD\"/dist"                  "$(bash_ev 'rm -rf "$BUILD"/dist')"
expect 0 $DG "r8 rm -rf ~/Documents/proj/target"           "$(bash_ev 'rm -rf ~/Documents/proj/target')"
expect 0 $DG "r8 rm -rf \$HOME/.cache/x/y"                 "$(bash_ev 'rm -rf $HOME/.cache/x/y')"
expect 0 $DG "r8 rm -rf /tmp/x"                            "$(bash_ev 'rm -rf /tmp/x')"
expect 0 $DG "r8 rm -rf node_modules dist"                 "$(bash_ev 'rm -rf node_modules dist')"
expect 0 $DG "r8 rm -rf ./target/*"                        "$(bash_ev 'rm -rf ./target/*')"
expect 0 $DG "r8 rm \$HOME/file (no -r)"                   "$(bash_ev 'rm $HOME/file.txt')"
expect 0 $DG "r8 echo \$HOME"                              "$(bash_ev 'echo $HOME; ls ~')"
# 5. environment dumps
SR=secret-read-gate
expect 2 $SR "r8 env -0"                                   "$(bash_ev 'env -0')"
expect 2 $SR "r8 env --null"                               "$(bash_ev 'env --null')"
expect 2 $SR "r8 env -u X (no command)"                    "$(bash_ev 'env -u X')"
expect 2 $SR "r8 env VAR=x (no command)"                   "$(bash_ev 'env VAR=x')"
expect 2 $SR "r8 env | grep"                               "$(bash_ev 'env | grep KEY')"
expect 2 $SR "r8 printenv -0"                              "$(bash_ev 'printenv -0')"
expect 2 $SR "r8 printenv --null"                          "$(bash_ev 'printenv --null')"
expect 2 $SR "r8 export -p"                                "$(bash_ev 'export -p')"
expect 2 $SR "r8 declare -p"                               "$(bash_ev 'declare -p')"
expect 2 $SR "r8 declare -x"                               "$(bash_ev 'declare -x')"
expect 2 $SR "r8 declare -px"                              "$(bash_ev 'declare -px')"
expect 2 $SR "r8 declare (bare)"                           "$(bash_ev 'declare')"
expect 2 $SR "r8 typeset -p"                               "$(bash_ev 'typeset -p')"
expect 2 $SR "r8 typeset -x"                               "$(bash_ev 'typeset -x')"
expect 2 $SR "r8 compgen -v"                               "$(bash_ev 'compgen -v')"
expect 2 $SR "r8 compgen -e"                               "$(bash_ev 'compgen -e')"
expect 2 $SR "r8 compgen -A variable"                      "$(bash_ev 'compgen -A variable')"
expect 2 $SR "r8 compgen -v | grep"                        "$(bash_ev 'compgen -v | grep KEY')"
expect 2 $SR "r8 set -o posix; set"                        "$(bash_ev 'set -o posix; set')"
expect 2 $SR "r8 bash -c export -p"                        "$(bash_ev "bash -c 'export -p'")"
expect 2 $SR "r8 sudo env"                                 "$(bash_ev 'sudo env')"
expect 2 $SR "r8 xargs printenv -0"                        "$(bash_ev 'echo | xargs printenv -0')"
expect 0 $SR "r8 env VAR=x cmd"                            "$(bash_ev 'env VAR=x python3 app.py')"
expect 0 $SR "r8 env -i VAR=x cmd"                         "$(bash_ev 'env -i PATH=/usr/bin VAR=x ls')"
expect 0 $SR "r8 env -u X cmd"                             "$(bash_ev 'env -u HTTP_PROXY curl -s example.com')"
expect 2 $SR "r8 env -S string (blocked since 0.1.3)"      "$(bash_ev "env -S 'FOO=1 ls'")"
expect 0 $SR "r8 env -i (empty env)"                       "$(bash_ev 'env -i')"
expect 0 $SR "r8 printenv NAME"                            "$(bash_ev 'printenv HOME')"
expect 0 $SR "r8 printenv -0 NAME"                         "$(bash_ev 'printenv -0 HOME PATH')"
expect 0 $SR "r8 export NAME=value"                        "$(bash_ev 'export FOO=bar')"
expect 0 $SR "r8 export -n NAME"                           "$(bash_ev 'export -n FOO')"
expect 0 $SR "r8 declare -p NAME"                          "$(bash_ev 'declare -p FOO')"
expect 0 $SR "r8 declare -x NAME=v"                        "$(bash_ev 'declare -x FOO=bar')"
expect 0 $SR "r8 declare -a arr"                           "$(bash_ev 'declare -a arr=(1 2)')"
expect 0 $SR "r8 typeset -i n=3"                           "$(bash_ev 'typeset -i n=3')"
expect 0 $SR "r8 compgen -c (commands)"                    "$(bash_ev 'compgen -c git')"
expect 0 $SR "r8 compgen -f (files)"                       "$(bash_ev 'compgen -f src/')"
expect 0 $SR "r8 compgen -W words"                         "$(bash_ev 'compgen -W "a b" -- a')"
expect 0 $SR "r8 set -euo pipefail"                        "$(bash_ev 'set -euo pipefail; ls')"
expect 0 $SR "r8 set -o posix"                             "$(bash_ev 'set -o posix')"
expect 0 $SR "r8 set -- args"                              "$(bash_ev 'set -- a b c')"
# --- v0.1.2 (security review of 0.1.1)
cd "$T/regproj" && mkdir -p .factory/t && cfg "true" "[]"
expect 2 test-evidence-gate "r9 re-register" "$(bash_ev 'git commit -m x')"
expect 2 state-guard "r9 agent runs _common.py unregister"       "$(bash_ev "python3 $HOOKS/_common.py unregister $T/regproj")"
expect 2 state-guard "r9 agent imports unregister_project"       "$(bash_ev "python3 -c 'import _common; _common.unregister_project(\"x\")'")"
expect 2 state-guard "r9 Bash names projects.json"               "$(bash_ev "sed -i s/x/y/ $T/state/projects.json")"
expect 2 state-guard "r9 Bash rm in state dir"                   "$(bash_ev "rm -f $T/state/projects.json")"
expect 2 state-guard "r9 Bash anything in state dir"             "$(bash_ev "ls $T/state/")"
expect 2 state-guard "r9 Edit projects.json"                     "$(write_ev "$T/state/projects.json")"
expect 2 state-guard "r9 Write elsewhere named projects.json"    "$(write_ev "/tmp/x/projects.json")"
expect 2 state-guard "r9 default-location projects.json"         "$(bash_ev 'cat ~/.local/state/agentunion-guardrails/projects.json')"
expect 0 state-guard "r9 unrelated unregister word"              "$(bash_ev 'npm run unregister-service')"
grep -q "$(python3 -c 'import os;print(os.path.realpath("."))')" "$T/state/projects.json"
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   registry intact after agent attempts"; else fail=$((fail+1)); echo "FAIL registry changed"; fi
rm -rf .factory
expect 2 test-evidence-gate "r9 folder gone, still gated" "$(bash_ev 'git commit -m x')"
echo "unregister project" | python3 -c 'import json,sys;print(json.dumps({"prompt":sys.stdin.read(),"session_id":"t"}))' | python3 "$HOOKS/approval-recorder.py" | grep -q "unregistered by the human"
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   human prompt unregisters cwd project"; else fail=$((fail+1)); echo "FAIL human unregister (cwd)"; fi
expect 0 test-evidence-gate "r9 after human unregister: gates off" "$(bash_ev 'git commit -m x')"
expect 0 approval-recorder "r9 unrelated prompt does not unregister" "$(prompt_ev 'please do not unregister project things')"
# gh extension
mkdir -p .factory/t
expect 2 $M "r9 gh extension exec"                         "$(bash_ev 'gh extension exec dash')"
expect 2 $M "r9 gh ext exec"                               "$(bash_ev 'gh ext exec dash')"
expect 2 $M "r9 gh extensions exec"                        "$(bash_ev 'gh extensions exec dash')"
expect 2 $M "r9 gh extension install"                      "$(bash_ev 'gh extension install owner/gh-evil')"
expect 2 $M "r9 gh extension create"                       "$(bash_ev 'gh extension create my-ext')"
expect 2 $M "r9 gh ext create"                             "$(bash_ev 'gh ext create my-ext')"
expect 2 $M "r9 gh extension upgrade --all"                "$(bash_ev 'gh extension upgrade --all')"
expect 2 $M "r9 gh extension exec after flag"              "$(bash_ev 'gh extension --help exec x')"
expect 0 $M "r9 gh extension list"                         "$(bash_ev 'gh extension list')"
expect 0 $M "r9 gh ext search"                             "$(bash_ev 'gh ext search foo')"
cfgset gh_allowed_subcommands '["owner/gh-dash"]'
expect 0 $M "r9 extension exec allowed by user config"     "$(bash_ev 'gh extension exec dash')"
expect 0 $M "r9 extension install owner/gh-dash allowed"   "$(bash_ev 'gh extension install owner/gh-dash')"
expect 2 $M "r9 other extension still blocked"             "$(bash_ev 'gh extension exec evil')"
cfg "true" "[]"
# env -S / - / -i audit
expect 2 $SR "r9 env -S ''"                                "$(bash_ev "env -S ''")"
expect 2 $SR "r9 env -S 'A=1'"                             "$(bash_ev "env -S 'A=1'")"
expect 2 $SR "r9 env --split-string='A=1'"                 "$(bash_ev "env --split-string='A=1'")"
expect 2 $SR "r9 env --split-string ''"                    "$(bash_ev "env --split-string ''")"
expect 2 $SR "r9 env -SA=1"                                "$(bash_ev "env -SA=1")"
expect 2 $SR "r9 env -S '-u X'"                            "$(bash_ev "env -S '-u X'")"
expect 2 $SR "r9 env -S"                                   "$(bash_ev "env -S")"
expect 2 $SR "r9 env -S 'A=1 ls' (-S never parsed)"                          "$(bash_ev "env -S 'A=1 ls'")"
expect 2 $SR "r9 env -S 'ls -la' (-S never parsed)"                          "$(bash_ev "env -S 'ls -la'")"
expect 2 $SR "r9 env -S 'printenv -0' (inner dump)"        "$(bash_ev "env -S 'printenv -0'")"
expect 0 $SR "r9 env - A=1 (clears env)"                   "$(bash_ev 'env - A=1')"
expect 0 $SR "r9 env -i A=1"                               "$(bash_ev 'env -i A=1')"
expect 2 $SR "r9 env -u A B=1 (inherited env printed)"     "$(bash_ev 'env -u A B=1')"
expect 2 $SR "r9 env -C /tmp (inherited env printed)"      "$(bash_ev 'env -C /tmp')"

# --- v0.1.3
expect 2 $SR "r10 env -SVAL"                               "$(bash_ev "env -Sprintenv")"
expect 2 $SR "r10 env -S'ls -la'"                          "$(bash_ev "env -S'ls -la'")"
expect 2 $SR "r10 env --split-string=VAL"                  "$(bash_ev "env --split-string='ls'")"
expect 2 $SR "r10 env --split-string VAL"                  "$(bash_ev "env --split-string 'ls'")"
expect 2 $SR "r10 env -iS cluster"                         "$(bash_ev "env -iS 'ls'")"
expect 2 $SR "r10 env -S before a command"                 "$(bash_ev "env -S 'A=1' ls")"
expect 2 $SR "r10 env -u X -S ''"                          "$(bash_ev "env -u X -S ''")"
expect 2 $SR "r10 sudo env -S"                             "$(bash_ev "sudo env -S 'ls'")"
expect 2 $SR "r10 bash -c env -S"                          "$(bash_ev "bash -c \"env -S 'ls'\"")"
expect 2 $SR "r10 env -u -i (value of -u is -i, no clear)" "$(bash_ev 'env -u -i')"
expect 2 $SR "r10 env -C -i (value of -C is -i)"           "$(bash_ev 'env -C -i')"
expect 2 $SR "r10 env -uiPATH (i is the value of -u)"      "$(bash_ev 'env -uiPATH')"
expect 2 $SR "r10 env -Ci (i is the value of -C)"          "$(bash_ev 'env -Ci')"
expect 2 $SR "r10 env -iv (cluster never clears)"          "$(bash_ev 'env -iv')"
expect 2 $SR "r10 env -ui"                                 "$(bash_ev 'env -ui')"
expect 0 $SR "r10 env -i alone"                            "$(bash_ev 'env -i')"
expect 0 $SR "r10 env --ignore-environment"                "$(bash_ev 'env --ignore-environment')"
expect 2 $SR "r10 env -i -v (-v not allowlisted)"            "$(bash_ev 'env -i -v')"
expect 0 $SR "r10 env -u X -i"                             "$(bash_ev 'env -u X -i')"
expect 0 $SR "r10 env -u X cmd still fine"                 "$(bash_ev 'env -u X ls')"
expect 0 $SR "r10 plain env VAR=x cmd"                     "$(bash_ev 'env A=1 B=2 ls -la')"
echo "$(bash_ev "env -S 'ls'")" | python3 "$HOOKS/secret-read-gate.py" 2>&1 >/dev/null | grep -q "plain .env VAR=x cmd"
if [ $? = 0 ]; then pass=$((pass+1)); echo "ok   env -S message suggests plain env VAR=x cmd"; else fail=$((fail+1)); echo "FAIL env -S message"; fi
cfgset gh_allowed_subcommands '["owner/gh-dash", "dash", "evil"]'
expect 2 $M "r10 plain-name entries are not extension entries" "$(bash_ev 'gh extension install evil')"
expect 2 $M "r10 plain-name entry does not allow gh evil"    "$(bash_ev 'gh evil')"
expect 0 $M "r10 gh dash (derived from owner/gh-dash)"       "$(bash_ev 'gh dash')"
expect 0 $M "r10 install exact entry"                        "$(bash_ev 'gh extension install owner/gh-dash')"
expect 0 $M "r10 install --force exact entry"                "$(bash_ev 'gh extension install --force owner/gh-dash')"
expect 0 $M "r10 install --pin v1 exact entry"               "$(bash_ev 'gh extension install owner/gh-dash --pin v1')"
expect 0 $M "r10 install --pin=v1 exact entry"               "$(bash_ev 'gh extension install --pin=v1 owner/gh-dash')"
expect 2 $M "r10 --pin value confusion (pin names entry)"    "$(bash_ev 'gh extension install --pin owner/gh-dash evil/gh-x')"
expect 2 $M "r10 --pin value confusion 2"                    "$(bash_ev 'gh extension install evil/gh-x --pin owner/gh-dash')"
expect 2 $M "r10 two arguments"                              "$(bash_ev 'gh extension install owner/gh-dash evil/gh-x')"
expect 2 $M "r10 local path install ."                       "$(bash_ev 'gh extension install .')"
expect 2 $M "r10 local path install ./x"                     "$(bash_ev 'gh extension install ./gh-dash')"
expect 2 $M "r10 local path install absolute"                "$(bash_ev 'gh extension install /tmp/gh-dash')"
expect 2 $M "r10 install --pin without value"                "$(bash_ev 'gh extension install owner/gh-dash --pin')"
expect 2 $M "r10 install unknown flag"                       "$(bash_ev 'gh extension install --weird owner/gh-dash')"
expect 2 $M "r10 install -- separator"                       "$(bash_ev 'gh extension install -- owner/gh-dash')"
expect 2 $M "r10 install name only (not qualified)"          "$(bash_ev 'gh extension install gh-dash')"
expect 2 $M "r10 install other owner same name"              "$(bash_ev 'gh extension install evil/gh-dash')"
expect 2 $M "r10 install URL"                                "$(bash_ev 'gh extension install https://github.com/owner/gh-dash')"
expect 0 $M "r10 exec derived name"                          "$(bash_ev 'gh extension exec dash --flag x')"
expect 2 $M "r10 exec other name"                            "$(bash_ev 'gh extension exec evil')"
expect 2 $M "r10 exec with flag before name"                 "$(bash_ev 'gh extension exec --x dash')"
expect 0 $M "r10 upgrade derived name"                       "$(bash_ev 'gh extension upgrade dash')"
expect 0 $M "r10 upgrade gh-dash --force"                    "$(bash_ev 'gh extension upgrade gh-dash --force')"
expect 2 $M "r10 upgrade --all"                              "$(bash_ev 'gh extension upgrade --all')"
expect 2 $M "r10 upgrade other"                              "$(bash_ev 'gh extension upgrade evil')"
expect 0 $M "r10 remove derived name"                        "$(bash_ev 'gh extension remove dash')"
expect 2 $M "r10 remove other"                               "$(bash_ev 'gh extension remove evil')"
expect 2 $M "r10 create entry-less"                          "$(bash_ev 'gh extension create dash')"
expect 2 $M "r10 create --precompiled value confusion"       "$(bash_ev 'gh extension create --precompiled go owner/gh-evil')"
expect 2 $M "r10 unknown extension subcommand"               "$(bash_ev 'gh extension frobnicate owner/gh-dash')"
expect 2 $M "r10 ext spelling, other"                        "$(bash_ev 'gh ext install ./x')"
expect 0 $M "r10 ext spelling, entry"                        "$(bash_ev 'gh ext install owner/gh-dash')"
expect 0 $M "r10 extension list/search/browse"               "$(bash_ev 'gh extension list; gh extension search x; gh ext browse')"
cfg "true" "[]"
expect 2 $M "r10 nothing allowed by default (install)"       "$(bash_ev 'gh extension install owner/gh-dash')"

# --- v0.1.4
cd "$T/repo" && mkdir -p .factory && cfg "true" "[]"
expect 2 destructive-gate "r11 env -S 'rm -rf ~'"           "$(bash_ev "env -S 'rm -rf ~'")"
expect 2 destructive-gate "r11 env -S 'docker volume rm x'" "$(bash_ev "env -S 'docker volume rm x'")"
expect 2 merge-gate "r11 env -S 'gh pr merge 1'"            "$(bash_ev "env -S 'gh pr merge 1'")"
expect 2 merge-gate "r11 env -S merge, approved PR number"  "$(bash_ev "env -S 'gh pr merge 12 -R acme/main'")"
expect 2 deploy-gate "r11 env -S deploy"                    "$(bash_ev "env -S 'git push heroku-prod HEAD:main'")"
expect 2 secret-read-gate "r11 env -S 'printenv -0'"        "$(bash_ev "env -S 'printenv -0'")"
expect 2 disk-gate "r11 env -S npm install"                 "$(bash_ev "env -S 'npm install'")"
expect 2 test-evidence-gate "r11 env -S git commit"         "$(bash_ev "env -S 'git commit -m x'")"
expect 2 state-guard "r11 env -S anything (always on)"      "$(bash_ev "env -S 'ls'")"
expect 2 destructive-gate "r11 env --split-string=..."      "$(bash_ev "env --split-string='rm -rf ~'")"
expect 2 destructive-gate "r11 env -SVAL"                   "$(bash_ev "env -S'rm -rf ~'")"
expect 2 merge-gate "r11 sudo env -S merge"                 "$(bash_ev "sudo env -S 'gh pr merge 1'")"
expect 2 merge-gate "r11 bash -c env -S merge"              "$(bash_ev "bash -c \"env -S 'gh pr merge 1'\"")"
expect 0 destructive-gate "r11 plain env VAR=x rm build"    "$(bash_ev 'env A=1 rm -rf build')"
expect 0 merge-gate "r11 plain env VAR=x gh pr list"        "$(bash_ev 'env A=1 gh pr list')"
# env long-option abbreviations (GNU getopt unique prefixes)
for o in "--sp" "--split" "--split-s" "--split-string"; do
  expect 2 destructive-gate "r11 env $o 'rm -rf ~'"         "$(bash_ev "env $o 'rm -rf ~'")"
  expect 2 destructive-gate "r11 env $o='rm -rf ~'"         "$(bash_ev "env $o='rm -rf ~'")"
done
expect 2 merge-gate "r11 env --sp merge"                    "$(bash_ev "env --sp 'gh pr merge 1'")"
expect 2 secret-read-gate "r11 env --sp printenv"           "$(bash_ev "env --sp 'printenv -0'")"
expect 2 destructive-gate "r11 env --bogus rm (unknown option)" "$(bash_ev 'env --bogus rm -rf ~')"
expect 2 destructive-gate "r11 env --s ambiguous"           "$(bash_ev 'env --s rm -rf ~')"
expect 2 destructive-gate "r11 env --d ambiguous (debug/default-signal)" "$(bash_ev 'env --d rm -rf ~')"
expect 2 destructive-gate "r11 env --i ambiguous"           "$(bash_ev 'env --i rm -rf ~')"
expect 2 destructive-gate "r11 env -- unknown first"        "$(bash_ev 'env --zzz=1 true')"
expect 0 destructive-gate "r11 env --unset X cmd"           "$(bash_ev 'env --unset X ls')"
expect 2 destructive-gate "r11 env --unse X cmd"            "$(bash_ev 'env --unse X ls')"
expect 0 destructive-gate "r11 env --unset=X cmd"           "$(bash_ev 'env --unset=X ls')"
expect 2 destructive-gate "r11 env --ch /tmp cmd"           "$(bash_ev 'env --ch /tmp ls')"
expect 2 destructive-gate "r11 env --chdir=/tmp cmd"        "$(bash_ev 'env --chdir=/tmp ls')"
expect 2 destructive-gate "r11 env --ignore-e cmd"          "$(bash_ev 'env --ignore-e A=1 ls')"
expect 2 destructive-gate "r11 env --ign ambiguous (ignore-environment/-signal)" "$(bash_ev 'env --ign A=1 ls')"
expect 0 destructive-gate "r11 env --null cmd"              "$(bash_ev 'env --null ls')"
expect 2 destructive-gate "r11 value of --unset is not skipped as cmd" "$(bash_ev 'env --unse X rm -rf ~')"
expect 2 destructive-gate "r11 env --ch dir then rm ~"      "$(bash_ev 'env --ch /tmp rm -rf ~')"
expect 2 merge-gate "r11 env --unset X gh pr merge"         "$(bash_ev 'env --unset X gh pr merge 99 -R acme/main')"
expect 2 secret-read-gate "r11 env --unset X (dump)"        "$(bash_ev 'env --unset X')"
expect 2 secret-read-gate "r11 env --unse -i (value is -i)" "$(bash_ev 'env --unse -i')"
expect 2 secret-read-gate "r11 env --chdir=/tmp (dump)"     "$(bash_ev 'env --chdir=/tmp')"
expect 2 secret-read-gate "r11 env --null (dump)"           "$(bash_ev 'env --null')"
expect 2 secret-read-gate "r11 env --ignore-e (clears)"     "$(bash_ev 'env --ignore-e')"
expect 0 secret-read-gate "r11 env --ignore-environment"    "$(bash_ev 'env --ignore-environment')"
expect 0 secret-read-gate "r11 env --help"                  "$(bash_ev 'env --help')"
expect 0 secret-read-gate "r11 env --version"               "$(bash_ev 'env --version')"
expect 0 secret-read-gate "r11 env -- cmd"                  "$(bash_ev 'env -- ls')"

# --- v0.1.5: env option handling is allowlist-only
E=destructive-gate
for o in "-C /tmp" "-a x" "-P /bin" "-L x" "-U x" "-v" "-ui" "-Ci" "-iv" "-uiPATH" "-uPATH" "-iu X" "-S x" "-0v" "--argv0 x" "--argv0=x" "--debug" "--block-signal" "--default-signal=INT" "--ignore-signal" "--list-signal-handling" "--chdir /tmp" "--split-string x" "--ignore-e" "--null=1" "--unset=" "-z"; do
  expect 2 $E "r12 env $o rm -rf ~ (not allowlisted)" "$(bash_ev "env $o rm -rf ~")"
  expect 2 merge-gate "r12 env $o gh pr merge"       "$(bash_ev "env $o gh pr merge 1 -R acme/main")"
done
expect 2 secret-read-gate "r12 env -a x (dump-like)"    "$(bash_ev 'env -a x')"
expect 2 secret-read-gate "r12 env -P /bin (dump-like)" "$(bash_ev 'env -P /bin')"
expect 2 secret-read-gate "r12 env -0 (dump)"           "$(bash_ev 'env -0')"
expect 2 secret-read-gate "r12 env --null (dump)"       "$(bash_ev 'env --null')"
expect 2 secret-read-gate "r12 env -u X (dump)"         "$(bash_ev 'env -u X')"
expect 2 secret-read-gate "r12 env --unset X (dump)"    "$(bash_ev 'env --unset X')"
expect 2 secret-read-gate "r12 env --unset=X (dump)"    "$(bash_ev 'env --unset=X')"
expect 2 secret-read-gate "r12 env A=1 (dump)"          "$(bash_ev 'env A=1')"
expect 0 $E "r12 env -i cmd"                            "$(bash_ev 'env -i ls')"
expect 0 $E "r12 env --ignore-environment cmd"          "$(bash_ev 'env --ignore-environment ls')"
expect 0 $E "r12 env - cmd"                             "$(bash_ev 'env - A=1 ls')"
expect 0 $E "r12 env -u NAME cmd"                       "$(bash_ev 'env -u HTTP_PROXY ls')"
expect 0 $E "r12 env -u A -u B cmd"                     "$(bash_ev 'env -u A -u B ls')"
expect 0 $E "r12 env --unset NAME cmd"                  "$(bash_ev 'env --unset A ls')"
expect 0 $E "r12 env --unset=NAME cmd"                  "$(bash_ev 'env --unset=A ls')"
expect 0 $E "r12 env -- cmd"                            "$(bash_ev 'env -- ls')"
expect 0 $E "r12 env -i -- A=1 cmd"                     "$(bash_ev 'env -i -- A=1 ls')"
expect 0 $E "r12 env -0 cmd (harmless with command)"    "$(bash_ev 'env -0 ls')"
expect 0 $E "r12 env A=1 B=2 cmd"                       "$(bash_ev 'env A=1 B=2 ls')"
expect 0 $E "r12 /usr/bin/env cmd"                      "$(bash_ev '/usr/bin/env A=1 ls')"
expect 2 $E "r12 /usr/bin/env -a x"                     "$(bash_ev '/usr/bin/env -a x rm -rf ~')"
expect 2 $E "r12 xargs env -P"                          "$(bash_ev 'echo | xargs env -P /bin rm -rf ~')"
expect 2 $E "r12 command env -C"                        "$(bash_ev 'command env -C /tmp rm -rf ~')"
expect 2 $E "r12 nohup env -L"                          "$(bash_ev 'nohup env -L x rm -rf ~')"
expect 0 merge-gate "r12 env --help alone"              "$(bash_ev 'env --help')"
expect 0 merge-gate "r12 env --version alone"           "$(bash_ev 'env --version')"
expect 2 $E "r12 env --help with args"                  "$(bash_ev 'env --help rm -rf ~')"
# unparseable lines that mention env fail closed
expect 2 $E "r12 unbalanced quote: env -S 'rm -rf ~"    "$(bash_ev "env -S 'rm -rf ~")"
expect 2 merge-gate "r12 unbalanced quote: env -S \"gh pr merge 1" "$(bash_ev 'env -S "gh pr merge 1')"
expect 2 secret-read-gate "r12 unbalanced quote with env"   "$(bash_ev "echo 'x; env")"
expect 2 state-guard "r12 unbalanced quote with env (always on)" "$(bash_ev 'ls "a; env')"
expect 2 $E "r12 unbalanced, env after punctuation"    "$(bash_ev "true;env 'x")"
expect 2 $E "r12 unbalanced quote without env word (0.1.6: blocks)"    "$(bash_ev "echo 'unterminated")"
expect 0 $E "r12 word environment is not env"          "$(bash_ev 'echo environment variables')"
expect 0 $E "r12 hyphenated word is not env"           "$(bash_ev 'echo my-env')"

# --- v0.1.6: every unparseable line blocks, for every gate
for g in destructive-gate merge-gate secret-read-gate deploy-gate disk-gate state-guard test-evidence-gate browser-singleton; do
  expect 2 $g "r13 e\"n\"v -S unbalanced"           "$(bash_ev "e\"n\"v -S 'rm -rf ~")"
  expect 2 $g "r13 \\env -S unbalanced"             "$(bash_ev '\env -S "gh pr merge 1')"
  expect 2 $g "r13 e''nv -S unbalanced"             "$(bash_ev "e''nv -S 'rm -rf ~")"
  expect 2 $g "r13 plain unbalanced quote"          "$(bash_ev "echo 'hi")"
done
expect 2 state-guard "r13 unbalanced double quote, no env, no gh" "$(bash_ev 'echo "unterminated; ls')"
expect 2 state-guard "r13 nesting too deep"         "$(bash_ev 'echo $(echo $(echo $(echo $(echo $(echo $(echo $(echo $(echo hi)))))))))')"
expect 2 merge-gate "r13 unbalanced inside bash -c" "$(bash_ev "bash -c 'echo \"x'")"
expect 0 state-guard "r13 well-quoted line still passes"  "$(bash_ev "echo 'it is fine' \"and this\"; ls")"
expect 0 destructive-gate "r13 apostrophe inside double quotes" "$(bash_ev "echo \"it's fine\"")"
expect 0 merge-gate "r13 heredoc body with apostrophe"      "$(bash_ev $'cat <<EOF\nit\'s a heredoc\nEOF')"

cfg "true" "[]"
cd "$T/bare"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
