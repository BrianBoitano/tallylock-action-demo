#!/usr/bin/env bash
# Live scenario T-6 to T-15 of the TallyLock release check (spec 9.3) on the demo repository.
#
# Needs gh, git and python3, and in the environment:
#   GH_TOKEN    a token with admin rights on the demo repository, the workflow scope and the right to fork it.
#               This script hands it to gh and git only through the environment and never prints it.
#   ACTION_SHA  the 40-hex commit of TriplePassLabs/tallylock-action under test.
# Optional: REPO (default TriplePassLabs/tallylock-action-demo), WORK (local folder, default under TMPDIR),
#           FORCE=1 to run a case again that already passed.
#           SERIES=N to run the whole suite again on new tags: v0.1.0 becomes vN.1.0, beta/v0.4.0-rc1 becomes
#           beta/vN.4.0-rc1, the gates are named release-sN and beta-sN, the store branch is tallylock-ledger-sN,
#           and WORK and the state are the series' own. The first case writes these names into the workflows
#           literally, with the action commit, because fork pull request runs get no repository variables.
#
# Run scenario/setup.sh once first. Then run every case in order, or one case:
#   bash scenario/run.sh all
#   bash scenario/run.sh T-9
# Each case pushes one change at a time, waits for its workflow run, checks the run, the gate report, the store
# branch and the release, and prints PASS or FAIL with the run URL. State (run IDs, what was pushed, results)
# is kept in $WORK/state.json, so a case whose tag was already pushed re-checks its recorded run instead of
# pushing again, and later cases find the runs of earlier ones.
set -euo pipefail
REPO=${REPO:-TriplePassLabs/tallylock-action-demo}
SERIES=${SERIES:-}
[[ -z "$SERIES" || "$SERIES" =~ ^[1-9][0-9]{0,2}$ ]] || { echo "SERIES must be a whole number from 1 to 999" >&2; exit 2; }
# A series shifts every tag (v0.X.Y becomes vSERIES.X.Y), and uses its own gate names, ledger branch and WORK.
WORK=${WORK:-${TMPDIR:-/tmp}/tallylock-action-demo-scenario${SERIES:+-s$SERIES}}
STATE=$WORK/state.json
GATE=release${SERIES:+-s$SERIES}
BETA=beta${SERIES:+-s$SERIES}
LEDGER=tallylock-ledger${SERIES:+-s$SERIES}
T12_BRANCH=t12-fork-pr${SERIES:+-s$SERIES}
tg() { if [ -n "$SERIES" ]; then printf '%s\n' "${1/v0./v$SERIES.}"; else printf '%s\n' "$1"; fi; }
export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for tool in gh git python3; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
: "${GH_TOKEN:?Set GH_TOKEN in the environment. This script never prints it.}"
[[ "${ACTION_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || die "Set ACTION_SHA to the 40-hex commit of tallylock-action to test"
mkdir -p "$WORK"

# git through gh's credential helper, so the token stays in the environment.
g() { git -C "$WORK/repo" -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }

# Small JSON helpers (python3, standard library only).
state_get() {
  python3 - "$STATE" "$1" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
value = json.loads(path.read_text()) if path.exists() else {}
for key in sys.argv[2].split("."):
    value = value.get(key) if isinstance(value, dict) else None
print("" if value is None else value)
PY
}
state_set() {
  python3 - "$STATE" "$1" "$2" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
data = json.loads(path.read_text()) if path.exists() else {}
node, keys = data, sys.argv[2].split(".")
for key in keys[:-1]:
    node = node.setdefault(key, {})
node[keys[-1]] = sys.argv[3]
path.write_text(json.dumps(data, indent=1, sort_keys=True) + "\n")
PY
}
# jget FILE EXPR: a Python expression over the JSON value d (expressions are fixed in this script).
jget() {
  python3 - "$1" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
value = eval(sys.argv[2], {"d": d})
print(value if isinstance(value, str) else json.dumps(value))
PY
}

# Checks. expect DESCRIPTION COMMAND...: the command's success is the check.
FAILS=0
expect() {
  local what=$1
  shift
  if "$@"; then printf '  ok    %s\n' "$what"; else printf '  FAIL  %s\n' "$what"; FAILS=$((FAILS + 1)); fi
}
eq() { [ "$1" = "$2" ] || { printf '        expected [%s], got [%s]\n' "$2" "$1"; return 1; }; }
has() { grep -qF -- "$2" <<<"$1" || { printf '        [%s] not found\n' "$2"; return 1; }; }
hasnt() { ! grep -qF -- "$2" <<<"$1" || { printf '        [%s] found\n' "$2"; return 1; }; }
not() { ! "$@"; }

# Runs.
find_run() { # WORKFLOW_FILE HEAD_BRANCH EVENT -> newest run ID, waiting up to 10 minutes for it to appear
  local id i
  for i in $(seq 1 60); do
    id=$(gh run list -R "$REPO" --workflow "$1" --event "$3" --limit 50 --json databaseId,headBranch \
      --jq "map(select(.headBranch == \"$2\")) | .[0].databaseId // empty")
    [ -n "$id" ] && { echo "$id"; return 0; }
    sleep 10
  done
  die "no $1 run for $2 appeared within 10 minutes"
}
wait_run() { # RUN_ID [ATTEMPT]: wait until that attempt has completed (up to 40 minutes, queued runs included)
  local state i
  for i in $(seq 1 240); do
    state=$(gh run view "$1" -R "$REPO" --json attempt,status --jq '"\(.attempt) \(.status)"')
    [ "$state" = "${2:-1} completed" ] && return 0
    sleep 10
  done
  die "run $1 attempt ${2:-1} did not complete within 40 minutes"
}
conclusion() { gh run view "$1" -R "$REPO" --json conclusion --jq .conclusion; }
job_field() { gh run view "$1" -R "$REPO" --json jobs --jq ".jobs[] | select(.name == \"$2\") | .$3"; }
job_names() { gh run view "$1" -R "$REPO" --json jobs --jq '[.jobs[].name] | sort | join(" ")'; }
job_log() { gh run view "$1" -R "$REPO" --log --job "$(job_field "$1" "$2" databaseId)"; }
annotations() { gh api "repos/$REPO/check-runs/$(job_field "$1" "$2" databaseId)/annotations" --jq '.[].message'; }
url_of() { gh run view "$1" -R "$REPO" --json url --jq .url; }

artifact() { # RUN_ID NAME -> folder with the newest artifact of that name, unpacked
  local dest="$WORK/artifacts/$1-$2-$RANDOM" aid
  aid=$(gh api "repos/$REPO/actions/runs/$1/artifacts?per_page=100" \
    --jq "[.artifacts[] | select(.name == \"$2\")] | sort_by(.created_at) | last | .id // empty")
  [ -n "$aid" ] || { echo "$dest-missing"; return 0; }
  mkdir -p "$dest"
  gh api "repos/$REPO/actions/artifacts/$aid/zip" > "$dest.zip"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$dest.zip" "$dest"
  echo "$dest"
}
all_artifacts() { # RUN_ID DEST: every artifact of the run, all attempts
  local aid
  mkdir -p "$2"
  for aid in $(gh api "repos/$REPO/actions/runs/$1/artifacts?per_page=100" --jq '.artifacts[].id'); do
    gh api "repos/$REPO/actions/artifacts/$aid/zip" > "$2/$aid.zip"
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$2/$aid.zip" "$2/$aid"
  done
}
no_outputs() { # DIR: no stdout.log, stderr.log or import export file anywhere under DIR
  local found
  found=$(find "$1" \( -name stdout.log -o -name stderr.log -o -path '*/import/*' \) -print | head -5)
  [ -z "$found" ] || { printf '        found: %s\n' $found; return 1; }
}
artifact_names() { gh api "repos/$REPO/actions/runs/$1/artifacts?per_page=100" --jq '[.artifacts[].name] | sort | unique | join(" ")'; }

# The repository.
prepare() {
  if [ ! -d "$WORK/repo/.git" ]; then gh repo clone "$REPO" "$WORK/repo" -- -q; fi
  g fetch -q --tags --force origin
  g checkout -q main
  g reset -q --hard origin/main
}
push_main() { g push -q origin HEAD:refs/heads/main; }
remote_tag() { g ls-remote --tags origin "refs/tags/$1" | grep -q .; }
push_tag() { # TAG [COMMIT]: create and push the tag unless the remote already has it
  if remote_tag "$1"; then echo "  (tag $1 already pushed; checking its recorded run)"; return 0; fi
  g tag "$1" "${2:-HEAD}"
  g push -q origin "refs/tags/$1"
}
edit_calc() { # break or fix multiplication in src/calc.py
  python3 - "$WORK/repo/src/calc.py" "$1" <<'PY'
import sys
from pathlib import Path
path, mode = Path(sys.argv[1]), sys.argv[2]
good, bad = "return a * b\n", "return a * b + (1 if a == 7 else 0)\n"
text = path.read_text()
path.write_text(text.replace(good, bad) if mode == "break" else text.replace(bad, good))
PY
}
store_tip() { gh api "repos/$REPO/branches/$LEDGER" --jq .commit.sha; }
store_tree() { # DEST: the store branch's files
  g fetch -q origin "refs/heads/$LEDGER"
  rm -rf "$1" && mkdir -p "$1"
  g archive FETCH_HEAD | tar -x -C "$1"
}
ruleset() { # NAME active|disabled
  local id
  id=$(gh api "repos/$REPO/rulesets" --jq ".[] | select(.name == \"$1\") | .id")
  [ -n "$id" ] || die "ruleset '$1' not found: run scenario/setup.sh first"
  gh api -X PUT "repos/$REPO/rulesets/$id" -f enforcement="$2" --silent
}
force_store() { # COMMIT: put the store branch on COMMIT, with the branch ruleset off for that one push
  ruleset "tallylock ledger store" disabled
  g push -q --force origin "$1:refs/heads/$LEDGER" || { ruleset "tallylock ledger store" active; return 1; }
  ruleset "tallylock ledger store" active
}
tag_run() { # CASE WORKFLOW TAG: the recorded run of the case, or the newest run for the tag
  local id
  id=$(state_get "$1.run")
  [ -n "$id" ] || id=$(find_run "$2" "$3" push)
  state_set "$1.run" "$id"
  echo "$id"
}

# The cases.
pin() {
  # The commit, the gate names and the store branch are written into the workflows literally: a fork pull
  # request run gets no repository variables, so nothing a check needs may come from vars.
  python3 - "$WORK/repo/.github/workflows" "$ACTION_SHA" "$GATE" "$BETA" "$LEDGER" <<'PY'
import re, sys
from pathlib import Path
folder, sha, gate, beta, ledger = sys.argv[1:]
for path in Path(folder).glob("*.yml"):
    text = path.read_text()
    text = re.sub(r"(TriplePassLabs/tallylock-action(?:/store|/attach)?)@(?:ACTION_SHA|[0-9a-f]{40})",
                  rf"\g<1>@{sha}", text)
    text = re.sub(r"(?m)^(\s+name: )release(?:-s[0-9]+)?$", rf"\g<1>{gate}", text)
    text = re.sub(r"(?m)^(\s+name: )beta(?:-s[0-9]+)?$", rf"\g<1>{beta}", text)
    text = re.sub(r"(?m)^(\s+ledger-branch: )tallylock-ledger(?:-s[0-9]+)?$", rf"\g<1>{ledger}", text)
    path.write_text(text)
PY
  if ! g diff --quiet; then
    g commit -q -am "Pin tallylock-action to ${ACTION_SHA:0:12}${SERIES:+, series $SERIES gate names and store branch}"
    push_main
  fi
}

t6() {
  if [ -z "$(state_get T-6.secret_reset)" ]; then
    gh secret delete OPENAI_API_KEY -R "$REPO" >/dev/null 2>&1 || true
    state_set T-6.secret_reset yes
  fi
  pin
  push_tag $(tg v0.1.0)
  local id report dir plan8
  id=$(tag_run T-6 release.yml $(tg v0.1.0))
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  plan8=$(jget "$report" 'd["candidate"]["plan_id"][:8]')
  expect "the run succeeded" eq "$(conclusion "$id")" success
  expect "check, store, release and publish ran" eq "$(job_names "$id")" "check publish release store"
  expect "first adoption" eq "$(jget "$report" 'd["no_baseline"]["value"]')" first_adoption
  expect "no_baseline is a warning" eq "$(jget "$report" '[r["severity"] for r in d["reasons"] if r["code"] == "no_baseline"]')" '["warn"]'
  expect "the store branch exists" gh api "repos/$REPO/branches/$LEDGER" --silent
  expect "the release carries both files" eq "$(gh release view $(tg v0.1.0) -R "$REPO" --json assets --jq '[.assets[].name] | sort | join(" ")')" "tallylock-$GATE-$plan8.tallylock.json tallylock-$GATE-gate.json"
  expect "gh release verify $(tg v0.1.0) passes" gh release verify $(tg v0.1.0) -R "$REPO"
  rm -rf "$WORK/t6-artifacts" && all_artifacts "$id" "$WORK/t6-artifacts"
  expect "no artifact of the run holds stdout, stderr or an export file" no_outputs "$WORK/t6-artifacts"
  expect "the attached gate report records the store tip" eq "$(gh release download $(tg v0.1.0) -R "$REPO" -p tallylock-$GATE-gate.json -O - | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["store_tip"] or ""))')" 40
}

t7() {
  if [ -z "$(state_get T-7.pushed)" ]; then
    edit_calc break
    g commit -q -am "Break multiplication (T-7)"
    push_main
    state_set T-7.pushed yes
  fi
  push_tag $(tg v0.2.0)
  local id dir report plan tree="$WORK/t7-store"
  id=$(tag_run T-7 release.yml $(tg v0.2.0))
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  plan=$(jget "$report" 'd["candidate"]["plan_id"]')
  state_set T-7.plan "$plan"
  expect "the run failed" eq "$(conclusion "$id")" failure
  expect "check failed" eq "$(job_field "$id" check conclusion)" failure
  expect "store still ran" eq "$(job_field "$id" store conclusion)" success
  expect "release was skipped" eq "$(job_field "$id" release conclusion)" skipped
  expect "blocked with claim_worse" eq "$(jget "$report" '[d["verdict"], "claim_worse" in [r["code"] for r in d["reasons"]]]')" '["blocked", true]'
  expect "no release exists for $(tg v0.2.0)" not gh release view $(tg v0.2.0) -R "$REPO" --json tagName
  store_tree "$tree"
  expect "the blocked plan is in the store" test -f "$tree/.tallylock/plans/$plan/ledger.jsonl"
  rm -rf "$WORK/t7-artifacts" && all_artifacts "$id" "$WORK/t7-artifacts"
  expect "no artifact of the run holds stdout, stderr or an export file" no_outputs "$WORK/t7-artifacts"
}

t8() {
  local id value dir report attempt
  id=$(state_get T-7.run)
  [ -n "$id" ] || die "run T-7 first"
  value=$(state_get T-8.dummy)
  if [ -z "$value" ]; then
    value="tl-dummy-$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
    state_set T-8.dummy "$value"
  fi
  attempt=$(gh run view "$id" -R "$REPO" --json attempt --jq .attempt)
  if [ "$attempt" = 1 ]; then
    printf '%s' "$value" | gh secret set OPENAI_API_KEY -R "$REPO"
    gh run rerun "$id" -R "$REPO"
    sleep 15
  fi
  wait_run "$id" 2
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  expect "the re-run failed" eq "$(conclusion "$id")" failure
  expect "the gate report is from attempt 2" eq "$(jget "$report" 'd["context"]["run_attempt"]')" 2
  expect "the plan holds both runs' attempts (2 x 3) and is still blocked" eq "$(jget "$report" '[d["candidate"]["runs"], d["verdict"], d["claims"]["pass_rate"]]')" '[6, "blocked", "worse"]'
  # The eval writes "OPENAI_API_KEY set" or "unset" into its export's identifier, which each attempt's
  # case-results.json keeps (a kept file in the redacted store). The receipt holds no outputs.
  store_tree "$WORK/t8-store"
  plan=$(state_get T-7.plan)
  expect "the eval of the re-run saw OPENAI_API_KEY (attempts 4 to 6 say set)" eq "$(for n in 4 5 6; do grep -c "OPENAI_API_KEY set" "$WORK/t8-store/.tallylock/plans/$plan/attempts/run-$n/artifacts/case-results.json"; done | tr '\n' ' ')" "1 1 1 "
  expect "the first run's eval had no key (attempts 1 to 3 say unset)" eq "$(for n in 1 2 3; do grep -c "OPENAI_API_KEY unset" "$WORK/t8-store/.tallylock/plans/$plan/attempts/run-$n/artifacts/case-results.json"; done | tr '\n' ' ')" "1 1 1 "
  rm -rf "$WORK/t8-search" && all_artifacts "$id" "$WORK/t8-search/artifacts"
  expect "no artifact of the run holds stdout, stderr or an export file" no_outputs "$WORK/t8-search/artifacts"
  store_tree "$WORK/t8-search/store"
  expect "the value is in no artifact, receipt, gate report or store file" not grep -rqF -- "$value" "$WORK/t8-search"
  expect "the store job does not have OPENAI_API_KEY" has "$(job_log "$id" store)" "This job's environment: OPENAI_API_KEY unset"
}

t9() {
  if [ -z "$(state_get T-9.pushed)" ]; then
    edit_calc fix
    g commit -q -am "Fix multiplication (T-9)"
    push_main
    state_set T-9.pushed yes
  fi
  push_tag $(tg v0.2.1)
  local id dir report
  id=$(tag_run T-9 release.yml $(tg v0.2.1))
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  expect "the run succeeded" eq "$(conclusion "$id")" success
  expect "compared with $(tg v0.1.0)" eq "$(jget "$report" 'd["context"]["baseline_tag"]')" $(tg v0.1.0)
  expect "the claim line says plan 3 of 3 in repo" has "$(jget "$report" 'd["candidate"]["claim_set"]')" "(3 of 3 in repo)"
  expect "1 earlier plan since the baseline, 1 blocked" eq "$(jget "$report" '[d["earlier_plans"]["count"], d["earlier_plans"]["blocked"]]')" '[1, 1]'
  expect "the release exists and verifies" gh release verify $(tg v0.2.1) -R "$REPO"
  expect "the release (attach) job does not have OPENAI_API_KEY" has "$(job_log "$id" release)" "This job's environment: OPENAI_API_KEY unset"
}

t10() {
  if [ -z "$(state_get T-10.pushed)" ]; then
    cp "$WORK/repo/evals/lock-v2.json" "$WORK/repo/evals/lock.json"
    g commit -q -am "Change the lock (T-10)"
    push_main
    state_set T-10.pushed yes
  fi
  push_tag $(tg v0.3.0) "$(g rev-parse origin/main)"
  local id dir report
  id=$(tag_run T-10 release.yml $(tg v0.3.0))
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  expect "the run failed" eq "$(conclusion "$id")" failure
  expect "blocked with lock_changed" eq "$(jget "$report" '[d["verdict"], "lock_changed" in [r["code"] for r in d["reasons"]]]')" '["blocked", true]'
  if [ -z "$(state_get T-10.restored)" ]; then
    g checkout -q HEAD~1 -- evals/lock.json
    g commit -q -m "Restore the lock after T-10"
    push_main
    state_set T-10.restored yes
  fi
}

t11() {
  local before id tree="$WORK/t11-store" plan
  plan=$(state_get T-7.plan)
  [ -n "$plan" ] || die "run T-7 first"
  before=$(state_get T-11.before)
  if [ -z "$before" ]; then
    before=$(store_tip)
    state_set T-11.before "$before"
    g fetch -q origin "refs/heads/$LEDGER"
    rm -rf "$tree" && g worktree add -q --detach "$tree" "$before"
    python3 - "$tree/.tallylock/plans/$plan/ledger.jsonl" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
path.write_bytes(b"".join(path.read_bytes().splitlines(keepends=True)[:-1]))
PY
    git -C "$tree" commit -q -am "Truncate the $(tg v0.2.0) plan's ledger (T-11)"
    git -C "$tree" -c credential.helper= -c 'credential.helper=!gh auth git-credential' push -q origin "HEAD:refs/heads/$LEDGER"
    g worktree remove --force "$tree"
  fi
  push_tag $(tg v0.3.1) "$(g rev-parse origin/main)"
  id=$(tag_run T-11 release.yml $(tg v0.3.1))
  wait_run "$id"
  expect "the run failed" eq "$(conclusion "$id")" failure
  expect "blocked with ledger_store_rewritten (S-2)" has "$(annotations "$id" check)" "The ledger store branch was rewritten"
  if [ -z "$(state_get T-11.repaired)" ]; then
    force_store "$before"
    state_set T-11.repaired yes
  fi
  expect "the store branch is back on its earlier tip" eq "$(store_tip)" "$before"
}

t12() {
  local login fork pr id tip_before dir
  login=$(gh api user --jq .login)
  fork="$login/${REPO#*/}"
  gh api "repos/$fork" --silent 2>/dev/null || gh repo fork "$REPO" --clone=false --default-branch-only
  for _ in $(seq 1 30); do gh api "repos/$fork" --silent 2>/dev/null && break; sleep 10; done
  gh repo sync "$fork" --source "$REPO" --branch main --force
  tip_before=$(store_tip)
  pr=$(state_get T-12.pr)
  if [ -z "$pr" ]; then
    g checkout -q -B $T12_BRANCH origin/main
    printf '\nA line from a fork pull request (T-12).\n' >> "$WORK/repo/README.md"
    g commit -q -am "A fork pull request (T-12)"
    g push -q --force "https://github.com/$fork.git" HEAD:refs/heads/$T12_BRANCH
    g checkout -q main
    pr=$(gh pr create -R "$REPO" --head "$login:$T12_BRANCH" --base main --title "T-12: a fork pull request" \
      --body "Release check preview from a fork (TallyLock action scenario T-12). Not to be merged.")
    state_set T-12.pr "$pr"
  fi
  id=$(state_get T-12.run)
  [ -n "$id" ] || id=$(find_run preview.yml $T12_BRANCH pull_request)
  state_set T-12.run "$id"
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$GATE)
  expect "the check ran on the fork pull request" eq "$(job_field "$id" check conclusion)" success
  expect "only the check job ran" eq "$(job_names "$id")" check
  expect "no ledger artifact was uploaded" eq "$(artifact_names "$id")" tallylock-$GATE
  expect "the check job of the fork pull request had no secret" has "$(job_log "$id" check)" "This job's environment: OPENAI_API_KEY unset"
  expect "nothing was stored" eq "$(store_tip)" "$tip_before"
  gh pr close "$pr" -R "$REPO" >/dev/null 2>&1 || true
}

t13() {
  local id id2 dir report
  push_tag $(tg beta/v0.4.0-rc1) "$(g rev-parse origin/main)"
  id=$(tag_run T-13 beta.yml $(tg beta/v0.4.0-rc1))
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$BETA)
  expect "the beta prerelease passed as a first adoption" eq "$(jget "$dir/tallylock-$BETA-gate.json" '[d["verdict"], d["no_baseline"]["value"]]')" '["pass", "first_adoption"]'
  expect "$(tg beta/v0.4.0-rc1) is a prerelease" eq "$(gh release view $(tg beta/v0.4.0-rc1) -R "$REPO" --json isPrerelease --jq .isPrerelease)" true
  push_tag $(tg beta/v0.4.0) "$(g rev-parse origin/main)"
  id2=$(state_get T-13.run2)
  [ -n "$id2" ] || id2=$(find_run beta.yml $(tg beta/v0.4.0) push)
  state_set T-13.run2 "$id2"
  wait_run "$id2"
  dir=$(artifact "$id2" tallylock-$BETA)
  report="$dir/tallylock-$BETA-gate.json"
  expect "the stable beta tag is blocked" eq "$(conclusion "$id2")" failure
  expect "no_baseline not_found, not a first adoption" eq "$(jget "$report" '[d["no_baseline"]["value"], [r["severity"] for r in d["reasons"] if r["code"] == "no_baseline"]]')" '["not_found", ["block"]]'
  expect "no release for $(tg beta/v0.4.0)" not gh release view $(tg beta/v0.4.0) -R "$REPO" --json tagName
}

t14() {
  local plan id dir report attempt
  plan=$(state_get T-7.plan)
  [ -n "$plan" ] || die "run T-7 first"
  if ! remote_tag $(tg v0.2.2); then
    g checkout -q --detach $(tg v0.2.0)
    edit_calc fix
    g commit -q -am "Fix multiplication on a branch from $(tg v0.2.0) (T-14)"
    gh variable set TALLYLOCK_ON_EARLIER_BLOCKED --body block -R "$REPO"
    push_tag $(tg v0.2.2) HEAD
    g checkout -q main
  fi
  id=$(tag_run T-14 release.yml $(tg v0.2.2))
  wait_run "$id"
  attempt=$(gh run view "$id" -R "$REPO" --json attempt --jq .attempt)
  if [ "$attempt" = 1 ]; then
    dir=$(artifact "$id" tallylock-$GATE)
    report="$dir/tallylock-$GATE-gate.json"
    expect "on-earlier-blocked: block stops $(tg v0.2.2)" eq "$(jget "$report" '[d["verdict"], [r["severity"] for r in d["reasons"] if r["code"] == "earlier_plans_blocked"]]')" '["blocked", ["block"]]'
    expect "compared with $(tg v0.1.0)" eq "$(jget "$report" 'd["context"]["baseline_tag"]')" $(tg v0.1.0)
    expect "the blocked $(tg v0.2.0) plan is listed as blocked" eq "$(jget "$report" "[p['stored_verdict'] for p in d['earlier_plans']['plans'] if p['plan_id'] == '$plan']")" '["blocked"]'
    state_set T-14.block_failed "$FAILS"
    gh variable set TALLYLOCK_ON_EARLIER_BLOCKED --body warn -R "$REPO"
    gh run rerun "$id" -R "$REPO"
    sleep 15
  fi
  wait_run "$id" 2
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  expect "with warn, the re-run of the same tag passes" eq "$(conclusion "$id")" success
  expect "the warning names the earlier blocked plans" eq "$(jget "$report" '[r["severity"] for r in d["reasons"] if r["code"] == "earlier_plans_blocked"]')" '["warn"]'
  expect "at least 1 earlier plan blocked (v0.2.0's)" eq "$(jget "$report" "d['earlier_plans']['blocked'] >= 1 and any(p['plan_id'] == '$plan' for p in d['earlier_plans']['plans'])")" true
  printf '        summary line: %s earlier plans since the baseline, %s blocked\n' \
    "$(jget "$report" 'd["earlier_plans"]["count"]')" "$(jget "$report" 'd["earlier_plans"]["blocked"]')"
}

t15() {
  local before rebuilt id
  before=$(state_get T-15.before)
  if [ -z "$before" ]; then
    before=$(store_tip)
    state_set T-15.before "$before"
    g fetch -q origin "refs/heads/$LEDGER"
    rebuilt=$(g commit-tree "FETCH_HEAD^{tree}" -m "A rebuilt store that keeps every plan (T-15)")
    force_store "$rebuilt"
    state_set T-15.rebuilt "$rebuilt"
  fi
  push_tag $(tg v0.4.1) "$(g rev-parse origin/main)"
  id=$(tag_run T-15 release.yml $(tg v0.4.1))
  wait_run "$id"
  expect "the run failed" eq "$(conclusion "$id")" failure
  expect "blocked with ledger_store_rewritten (S-8)" has "$(annotations "$id" check)" "The ledger store branch was rebuilt"
  if [ -z "$(state_get T-15.repaired)" ]; then
    force_store "$before"
    state_set T-15.repaired yes
  fi
}

run_case() { # T-N FUNCTION: run one case and record PASS or FAIL with its run URL
  local tcase=$1 fn=$2 id url
  if [ "$(state_get "$tcase.result")" = PASS ] && [ "${FORCE:-0}" != 1 ]; then
    printf 'PASS %s (recorded) %s\n' "$tcase" "$(state_get "$tcase.url")"
    return 0
  fi
  printf '== %s\n' "$tcase"
  FAILS=0
  state_set "$tcase.result" RUNNING
  prepare
  "$fn"
  id=$(state_get "$tcase.run")
  url=""
  if [ -n "$id" ]; then url=$(url_of "$id"); fi
  if [ "$tcase" = T-8 ]; then url="$(url_of "$(state_get T-7.run)")/attempts/2"; fi
  state_set "$tcase.url" "$url"
  if [ "$FAILS" = 0 ]; then state_set "$tcase.result" PASS; else state_set "$tcase.result" FAIL; fi
  printf '%s %s %s\n' "$(state_get "$tcase.result")" "$tcase" "$url"
}

CASES=(T-6:t6 T-7:t7 T-8:t8 T-9:t9 T-10:t10 T-11:t11 T-12:t12 T-13:t13 T-14:t14 T-15:t15)
wanted=${1:-all}
selected=()
for item in "${CASES[@]}"; do
  if [ "$wanted" = all ] || [ "$wanted" = "${item%%:*}" ]; then selected+=("$item"); fi
done
[ "${#selected[@]}" -gt 0 ] || die "unknown case $wanted: use all or T-6 to T-15"
# Each case runs in a subshell, so a case that stops on an error is recorded as FAIL and the rest still run.
# (errexit is switched on inside the subshell explicitly: in an if or || context bash would ignore it.)
for item in "${selected[@]}"; do
  set +e
  (set -e; run_case "${item%%:*}" "${item##*:}")
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    printf 'FAIL %s stopped on an error (exit %s, see above)\n' "${item%%:*}" "$rc"
    state_set "${item%%:*}.result" FAIL
  fi
done
printf '\nResults (also in %s):\n' "$STATE"
status=0
for item in "${CASES[@]}"; do
  result=$(state_get "${item%%:*}.result")
  printf '%-6s %-7s %s\n' "${item%%:*}" "${result:-not run}" "$(state_get "${item%%:*}.url")"
done
for item in "${selected[@]}"; do
  [ "$(state_get "${item%%:*}.result")" = PASS ] || status=1
done
exit "$status"
