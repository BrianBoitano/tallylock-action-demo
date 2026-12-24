#!/usr/bin/env bash
# Live scenario T-6 to T-15 of the TallyLock release check (spec 9.3) on the demo repository, and T-L1 to T-L7
# (no T-L6) of signed labels (TallyLock 0.2 step 5, spec 8.5), and T-P1 to T-P23 of pull requests (TallyLock 0.3,
# Part 3, tallylock-action v2).
#
# Needs gh, git and python3, and in the environment:
#   GH_TOKEN    a token with admin rights on the demo repository, the workflow scope and the right to fork it.
#               This script hands it to gh and git only through the environment and never prints it.
#   ACTION_SHA  the 40-hex commit of TriplePassLabs/tallylock-action under test.
# git must commit with the address of a GitHub account that can write to the repository: its global user.email, or
# GIT_AUTHOR_EMAIL and GIT_COMMITTER_EMAIL. Without one the script does not start (see known_author).
# Optional: REPO (default TriplePassLabs/tallylock-action-demo), WORK (local folder, default under TMPDIR),
#           FORCE=1 to run a case again that already passed.
#           SCHEDULE_MINUTES=N for how long T-P15 waits for GitHub's schedule (90). Its workflow stays on main as long.
#           SERIES=N to run the whole suite again on new tags: v0.1.0 becomes vN.1.0, beta/v0.4.0-rc1 becomes
#           beta/vN.4.0-rc1, the gates are named release-sN and beta-sN, the store branch is tallylock-ledger-sN,
#           and WORK and the state are the series' own. The first case writes these names into the workflows
#           literally, with the action commit, because fork pull request runs get no repository variables.
#
# Run scenario/setup.sh once first. Then run every case in order, or one case:
#   bash scenario/run.sh all
#   bash scenario/run.sh T-9
#   SERIES=4 bash scenario/run.sh signed    (T-L1, T-L2, T-L3, T-L4, T-L5, T-L7, in that order)
#   SERIES=4 bash scenario/run.sh T-L4
#   SERIES=6 bash scenario/run.sh pulls     (T-P1 to T-P23, in that order)
#   SERIES=6 bash scenario/run.sh T-P3      (one case; each needs T-P1 first, and T-P4, T-P12 and T-P13 say what else)
# The signed-label cases need ACTION_SHA to be a commit of tallylock-action v1.1.0 or later, set
# sign: 'true' and id-token: write on the release job in release.yml, and install TallyLock for the reader's check
# only from the newest hash-pinned file in that commit's requirements/sign/ (pip and venv needed).
# T-6 to T-15 and the signed cases run the release workflows with repeat: '5', which v2's noise rule needs for six cases.
# Each case pushes one change at a time, waits for its workflow run, checks the run, the gate report, the store
# branch and the release, and prints PASS or FAIL with the run URL. State (run IDs, what was pushed, results)
# is kept in $WORK/state.json, so a case whose tag was already pushed re-checks its recorded run instead of
# pushing again, and later cases find the runs of earlier ones.
set -euo pipefail
REPO=${REPO:-TriplePassLabs/tallylock-action-demo}
SERIES=${SERIES:-}
[[ -z "$SERIES" || "$SERIES" =~ ^[1-9][0-9]{0,2}$ ]] || { echo "SERIES must be a whole number from 1 to 999" >&2; exit 2; }
SCHEDULE_MINUTES=${SCHEDULE_MINUTES:-90}
[[ "$SCHEDULE_MINUTES" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "SCHEDULE_MINUTES must be a whole number from 1 to 9999" >&2; exit 2; }
# A series shifts every tag (v0.X.Y becomes vSERIES.X.Y), and uses its own gate names, ledger branch and WORK.
WORK=${WORK:-${TMPDIR:-/tmp}/tallylock-action-demo-scenario${SERIES:+-s$SERIES}}
STATE=$WORK/state.json
GATE=release${SERIES:+-s$SERIES}
BETA=beta${SERIES:+-s$SERIES}
LEDGER=tallylock-ledger${SERIES:+-s$SERIES}
T12_BRANCH=t12-fork-pr${SERIES:+-s$SERIES}
TL7_BRANCH=tl7-fork-pr${SERIES:+-s$SERIES}
tg() { if [ -n "$SERIES" ]; then printf '%s\n' "${1/v0./v$SERIES.}"; else printf '%s\n' "$1"; fi; }
export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for tool in gh git python3; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
: "${GH_TOKEN:?Set GH_TOKEN in the environment. This script never prints it.}"
[[ "${ACTION_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || die "Set ACTION_SHA to the 40-hex commit of tallylock-action to test"
mkdir -p "$WORK"

# GitHub finds the account behind a commit by its email address, and its documentation ties a schedule to the account
# that committed the cron line. So this asks git which addresses it will use where the scenario commits, and stops at
# one that can belong to nobody. The config of the folder this script is in does not count there. A known account is not
# enough: T-P15 got no scheduled run with an address that ends in .invalid, and none in two later tries without one.
known_author() {
  local who mail where=/
  if [ -d "$WORK/repo/.git" ]; then where=$WORK/repo; fi
  for who in GIT_AUTHOR_IDENT GIT_COMMITTER_IDENT; do
    mail=$(git -C "$where" -c user.useConfigOnly=true var "$who" 2>/dev/null) || mail=""
    mail=${mail#*<}
    mail=${mail%%>*}
    case "$mail" in
      "" | *.invalid)
        die "git would commit as '${mail:-nobody}' ($who), and that is no GitHub account. GitHub's documentation ties" \
          "a schedule to the account that committed its cron line, so T-P15 could wait for nothing. Set git's global" \
          "user.email, or GIT_AUTHOR_EMAIL and GIT_COMMITTER_EMAIL, to the address of an account that can write to" \
          "$REPO." ;;
    esac
  done
}
known_author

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
    # v2 compares with the noise rule, and six cases need 5 runs for that.
    text = re.sub(r"(?m)^(\s+repeat: )'3'$", r"\g<1>'5'", text)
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
  # The signed cases leave signing on in release.yml, so a label may be there too.
  expect "the release carries both files" eq "$(gh release view $(tg v0.1.0) -R "$REPO" --json assets --jq '[.assets[].name | select(endswith(".label.sigstore.json") | not)] | sort | join(" ")')" "tallylock-$GATE-$plan8.tallylock.json tallylock-$GATE-gate.json"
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
  expect "the plan holds both runs' attempts (2 x 5) and is still blocked" eq "$(jget "$report" '[d["candidate"]["runs"], d["verdict"], d["claims"]["pass_rate"]]')" '[10, "blocked", "worse"]'
  # The eval writes "OPENAI_API_KEY set" or "unset" into its export's identifier, which each attempt's
  # case-results.json keeps (a kept file in the redacted store). The receipt holds no outputs.
  store_tree "$WORK/t8-store"
  plan=$(state_get T-7.plan)
  expect "the eval of the re-run saw OPENAI_API_KEY (attempts 6 to 10 say set)" eq "$(for n in 6 7 8 9 10; do grep -c "OPENAI_API_KEY set" "$WORK/t8-store/.tallylock/plans/$plan/attempts/run-$n/artifacts/case-results.json"; done | tr '\n' ' ')" "1 1 1 1 1 "
  expect "the first run's eval had no key (attempts 1 to 5 say unset)" eq "$(for n in 1 2 3 4 5; do grep -c "OPENAI_API_KEY unset" "$WORK/t8-store/.tallylock/plans/$plan/attempts/run-$n/artifacts/case-results.json"; done | tr '\n' ' ')" "1 1 1 1 1 "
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


# Signed labels (TallyLock 0.2 step 5, spec 8.5): T-L1 to T-L5 and T-L7. T-L6 needs a private repository and
# is the owner's. These cases use tags vS.10.0 to vS.11.2 (S is the series, 0 without one), which T-6 to T-15
# never use, and they need ACTION_SHA to be a commit of tallylock-action v1.1.0 or later.
tl_tag() { tg "$1"; }
tl() { "$WORK/tl-venv/bin/tallylock" "$@"; }
action_file() { # FOLDER DEST: the newest TallyLock file in a folder of the action under test; prints its name
  local file
  file=$(gh api "repos/TriplePassLabs/tallylock-action/contents/$1?ref=$ACTION_SHA" --jq '.[].name' |
    grep '^tallylock-' | sort -V | tail -1)
  [ -n "$file" ] || die "the action at $ACTION_SHA has no TallyLock file in $1"
  gh api "repos/TriplePassLabs/tallylock-action/contents/$1/$file?ref=$ACTION_SHA" \
    -H "Accept: application/vnd.github.raw" > "$2"
  echo "$file"
}
tl_install() { # TallyLock with the sign extra, installed only from the action's hash-pinned sign file
  local file
  if [ -x "$WORK/tl-venv/bin/tallylock" ]; then return 0; fi
  file=$(action_file requirements/sign "$WORK/tl-sign.txt")
  rm -rf "$WORK/tl-venv"
  python3 -m venv "$WORK/tl-venv"
  "$WORK/tl-venv/bin/python" -m pip install -q --disable-pip-version-check --require-hashes --only-binary :all: \
    --no-deps -r "$WORK/tl-sign.txt"
  [ "tallylock-$(tl --version).txt" = "$file" ] || die "the hashed install did not give the TallyLock of $file"
}
sign_config() { # on | drop-id-token | restore-id-token: edit release.yml, then commit and push when it changed
  python3 - "$WORK/repo/.github/workflows/release.yml" "$1" <<'PY'
import re, sys
from pathlib import Path
path, mode = Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
release = re.compile(r"(?m)^(    environment: release\n    permissions:\n      contents: write\n)(      id-token: write\n)?")
if mode == "on":
    # id-token: write on the release job only; sign: 'true' on attach; the T-L5 step, off unless the variable is set.
    text = release.sub(r"\g<1>      id-token: write\n", text, count=1)
    text = re.sub(r"(?m)^(    permissions:\n      contents: read\n)      id-token: write\n(    steps:\n      - run: echo \"Publish)",
                  r"\g<1>\g<2>", text)
    attach = re.compile(r"(?m)^      - name: Create the release with the receipt attached\n"
                        r"        uses: (TriplePassLabs/tallylock-action/attach@[0-9a-f]{40}[^\n]*)\n"
                        r"        with:\n((?:          [^\n]*\n)*)")
    match = attach.search(text)
    assert match, "the attach step was not found"
    block = match.group(0)
    if "sign: 'true'" not in block:
        block = block + "          sign: 'true'\n"
    if "TL5_BLOCK_SIGSTORE" not in text:
        block = ("      - name: Block Sigstore's signing services when TL5_BLOCK_SIGSTORE is true (T-L5)\n"
                 "        if: ${{ vars.TL5_BLOCK_SIGSTORE == 'true' }}\n"
                 "        run: echo '127.0.0.1 fulcio.sigstore.dev rekor.sigstore.dev' | sudo tee -a /etc/hosts\n\n"
                 + block)
    text = text[:match.start()] + block + text[match.end():]
elif mode == "drop-id-token":
    text = release.sub(r"\g<1>", text, count=1)
elif mode == "restore-id-token":
    text = release.sub(r"\g<1>      id-token: write\n", text, count=1)
path.write_text(text)
PY
  if ! g diff --quiet; then
    g commit -q -am "Signed labels: $1 (T-L${SERIES:+, series $SERIES})"
    push_main
  fi
}
push_atag() { # TAG: an annotated tag on HEAD, unless the remote already has it
  if remote_tag "$1"; then echo "  (tag $1 already pushed; checking its recorded run)"; return 0; fi
  g tag -a -m "Annotated release tag $1 (T-L4)" "$1" HEAD
  g push -q origin "refs/tags/$1"
}
no_release_or_draft() { # TAG: no release, draft or not, for the tag (the list shows drafts to a writer)
  eq "$(gh api "repos/$REPO/releases?per_page=100" --jq "[.[] | select(.tag_name == \"$1\")] | length")" 0
}
label_checks() { # CASE TAG: the three assets, verify-asset on each, and the reader's label verify
  local tag=$2 dir="$WORK/$1-assets" commit plan8 report receipt label names asset
  commit=$(g rev-parse "refs/tags/$tag^{commit}")
  rm -rf "$dir" && mkdir -p "$dir"
  gh release download "$tag" -R "$REPO" -D "$dir"
  report="$dir/tallylock-$GATE-gate.json"
  plan8=$(jget "$report" 'd["candidate"]["plan_id"][:8]')
  receipt="tallylock-$GATE-$plan8.tallylock.json"
  label="tallylock-$GATE-$plan8.tallylock.label.sigstore.json"
  names=$(gh release view "$tag" -R "$REPO" --json assets --jq '[.assets[].name] | sort | join(" ")')
  expect "the release has three assets: receipt file, gate report, signed label" eq "$names" "$(printf '%s\n' "$receipt" "tallylock-$GATE-gate.json" "$label" | LC_ALL=C sort | paste -sd ' ' -)"
  for asset in "$receipt" "tallylock-$GATE-gate.json" "$label"; do
    expect "gh release verify-asset $tag $asset" gh release verify-asset "$tag" "$dir/$asset" -R "$REPO"
  done
  tl_install
  local code=0
  tl label verify "$dir/$receipt" "$dir/$label" --github "$REPO" --json > "$dir/label-verify.json" || code=$?
  tl label verify "$dir/$receipt" "$dir/$label" --github "$REPO" --human > "$dir/label-verify.txt" || true
  expect "tallylock label verify --github $REPO exits 0" eq "$code" 0
  expect "the label is signed" eq "$(jget "$dir/label-verify.json" 'd["state"]')" signed
  expect "the certificate names the tag refs/tags/$tag" eq "$(jget "$dir/label-verify.json" 'd["signer"]["github"]["ref"]')" "refs/tags/$tag"
  expect "the human output names the tag and the commit ${commit:0:8}" has "$(cat "$dir/label-verify.txt")" "of refs/tags/$tag, commit ${commit:0:8}"
  state_set "$1.label_digest" "$(jget "$dir/label-verify.json" 'd["signer"]["github"]["digest"]')"
  state_set "$1.commit_binding" "$(jget "$dir/label-verify.json" 'd["signer"]["github"]["commit_binding"]')"
  state_set "$1.log_index" "$(jget "$dir/label-verify.json" 'd["log"]["log_index"]')"
}

tl1() {
  pin
  sign_config on
  push_tag $(tl_tag v0.10.0)
  local id tag=$(tl_tag v0.10.0)
  id=$(tag_run T-L1 release.yml "$tag")
  wait_run "$id"
  expect "the run succeeded" eq "$(conclusion "$id")" success
  expect "check, store, release and publish ran" eq "$(job_names "$id")" "check publish release store"
  label_checks T-L1 "$tag"
  expect "commit binding matched (a lightweight tag)" eq "$(state_get T-L1.commit_binding)" matched
  expect "the certificate's commit is the tagged commit" eq "$(state_get T-L1.label_digest)" "$(g rev-parse "refs/tags/$tag^{commit}")"
}

tl2() {
  local id tag=$(tl_tag v0.10.1)
  pin
  if ! remote_tag "$tag"; then
    sign_config on
    sign_config drop-id-token
  fi
  push_tag "$tag"
  id=$(tag_run T-L2 release.yml "$tag")
  wait_run "$id"
  expect "the run failed" eq "$(conclusion "$id")" failure
  expect "the check passed" eq "$(job_field "$id" check conclusion)" success
  expect "the release job failed" eq "$(job_field "$id" release conclusion)" failure
  expect "the release job names no_identity_token" has "$(job_log "$id" release)" "No identity token for signing"
  expect "no release or draft exists for $tag" no_release_or_draft "$tag"
  sign_config restore-id-token
}

tl3() {
  pin
  sign_config on
  if [ -z "$(state_get T-L3.pushed)" ]; then
    edit_calc break
    g commit -q -am "Break multiplication (T-L3)"
    push_main
    state_set T-L3.pushed yes
  fi
  push_tag $(tl_tag v0.11.0)
  local id dir report tag=$(tl_tag v0.11.0)
  id=$(tag_run T-L3 release.yml "$tag")
  wait_run "$id"
  dir=$(artifact "$id" tallylock-$GATE)
  report="$dir/tallylock-$GATE-gate.json"
  expect "the run failed" eq "$(conclusion "$id")" failure
  expect "the gate blocked" eq "$(jget "$report" 'd["verdict"]')" blocked
  expect "the release job (the only one that signs) was skipped" eq "$(job_field "$id" release conclusion)" skipped
  expect "no release or draft exists for $tag, so no label" no_release_or_draft "$tag"
  expect "no job of the run called label sign" not has "$(job_log "$id" check)$(job_log "$id" store)" "label sign"
  if [ -z "$(state_get T-L3.fixed)" ]; then
    edit_calc fix
    g commit -q -am "Fix multiplication (T-L3)"
    push_main
    state_set T-L3.fixed yes
  fi
}

tl4() {
  local id tag=$(tl_tag v0.11.1) digest kind head pointed
  pin
  sign_config on
  push_atag "$tag"
  id=$(tag_run T-L4 release.yml "$tag")
  wait_run "$id"
  expect "the run succeeded" eq "$(conclusion "$id")" success
  expect "$tag is an annotated tag" eq "$(g cat-file -t "refs/tags/$tag")" tag
  label_checks T-L4 "$tag"
  expect "commit binding matched or tag_declared" has " matched tag_declared " " $(state_get T-L4.commit_binding) "
  digest=$(state_get T-L4.label_digest)
  head=$(g rev-parse "refs/tags/$tag^{commit}")
  kind=$(g cat-file -t "$digest")
  if [ "$kind" = tag ]; then pointed=$(g cat-file -p "$digest" | sed -n 's/^object //p'); else pointed=$digest; fi
  printf '        .1.13 is a %s: %s\n' "$kind" "$digest"
  expect "git cat-file -p of the certificate's .1.13 points to the plan head" eq "$pointed" "$head"
}

tl5() {
  local id tag=$(tl_tag v0.11.2) attempt
  pin
  sign_config on
  id=$(state_get T-L5.run)
  if [ -z "$id" ]; then
    gh variable set TL5_BLOCK_SIGSTORE --body true -R "$REPO"
    push_tag "$tag" "$(g rev-parse origin/main)"
  fi
  id=$(tag_run T-L5 release.yml "$tag")
  attempt=$(gh run view "$id" -R "$REPO" --json attempt --jq .attempt)
  if [ "$attempt" = 1 ]; then
    wait_run "$id"
    expect "with fulcio and rekor mapped to 127.0.0.1 the run failed" eq "$(conclusion "$id")" failure
    expect "the release job failed with sign_failed" has "$(job_log "$id" release)" "Signing the receipt file failed, so no release was created."
    expect "the block step ran" has "$(job_log "$id" release)" "127.0.0.1 fulcio.sigstore.dev rekor.sigstore.dev"
    expect "no release or draft exists for $tag" no_release_or_draft "$tag"
    state_set T-L5.blocked_fails "$FAILS"
    gh variable set TL5_BLOCK_SIGSTORE --body false -R "$REPO"
    gh run rerun "$id" --failed -R "$REPO"
    sleep 15
  fi
  wait_run "$id" 2
  expect "the re-run without the block step succeeded" eq "$(conclusion "$id")" success
  expect "the re-run skipped the block step" hasnt "$(job_log "$id" release)" "127.0.0.1 fulcio.sigstore.dev"
  label_checks T-L5 "$tag"
}

tl7() {
  local login fork pr id tip_before releases_before
  pin
  sign_config on
  login=$(gh api user --jq .login)
  fork="$login/${REPO#*/}"
  gh api "repos/$fork" --silent 2>/dev/null || gh repo fork "$REPO" --clone=false --default-branch-only
  for _ in $(seq 1 30); do gh api "repos/$fork" --silent 2>/dev/null && break; sleep 10; done
  gh repo sync "$fork" --source "$REPO" --branch main --force
  tip_before=$(store_tip)
  releases_before=$(gh api "repos/$REPO/releases?per_page=100" --jq length)
  pr=$(state_get T-L7.pr)
  if [ -z "$pr" ]; then
    g checkout -q -B $TL7_BRANCH origin/main
    printf '\nA line from a fork pull request (T-L7, sign: true on main).\n' >> "$WORK/repo/README.md"
    g commit -q -am "A fork pull request (T-L7)"
    g push -q --force "https://github.com/$fork.git" HEAD:refs/heads/$TL7_BRANCH
    g checkout -q main
    pr=$(gh pr create -R "$REPO" --head "$login:$TL7_BRANCH" --base main --title "T-L7: a fork pull request" \
      --body "Release check preview from a fork, with signing on in release.yml (TallyLock action scenario T-L7). Not to be merged.")
    state_set T-L7.pr "$pr"
  fi
  id=$(state_get T-L7.run)
  [ -n "$id" ] || id=$(find_run preview.yml $TL7_BRANCH pull_request)
  state_set T-L7.run "$id"
  wait_run "$id"
  expect "the check ran on the fork pull request" eq "$(job_field "$id" check conclusion)" success
  expect "only the check job ran: no store, no attach" eq "$(job_names "$id")" check
  expect "no ledger artifact was uploaded" eq "$(artifact_names "$id")" tallylock-$GATE
  expect "nothing was stored" eq "$(store_tip)" "$tip_before"
  expect "no release was created" eq "$(gh api "repos/$REPO/releases?per_page=100" --jq length)" "$releases_before"
  expect "no label: the run never called label sign" not has "$(job_log "$id" check)" "label sign"
  gh pr close "$pr" -R "$REPO" >/dev/null 2>&1 || true
}
# Pull requests (tallylock-action v2, TallyLock 0.3 Part 3): T-P1 to T-P23. They need ACTION_SHA to be a commit of
# v2.1.6 or later. Everything runs on branches of this series: $PBASE holds the README's pull request workflow, an eval
# of 40 cases (scenario/pulls/) and their lock, $PBASE-weak is the same with six cases that fail, $PBASE-gone loses its
# baseline, $PBASE-race gets a merge right before a check, $PBASE-dead has an eval that gives no results, and
# $PBASE-plain has one that prints one number. Only T-P15 changes main, because GitHub runs a schedule nowhere else, and
# it puts main back. Only T-P10 changes the store branch, and it puts that back too. T-P13, T-P19 and T-P20 make a
# ruleset for one branch of the series and delete it at their end. Each case opens a pull request of its own unless it
# says which earlier case it goes on with.
PULLS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pulls
PBASE=pulls${SERIES:+-s$SERIES}
PGATE=pulls${SERIES:+-s$SERIES}
SIX='["case-01", "case-02", "case-03", "case-04", "case-05", "case-06"]'
tp() { "$WORK/tp-venv/bin/tallylock" "$@"; }
tp_install() { # the newest TallyLock of the action under test, only from its hash-pinned requirements file
  if [ -x "$WORK/tp-venv/bin/tallylock" ]; then return 0; fi
  action_file requirements "$WORK/tp-requirements.txt" > /dev/null
  rm -rf "$WORK/tp-venv"
  python3 -m venv "$WORK/tp-venv"
  "$WORK/tp-venv/bin/python" -m pip install -q --disable-pip-version-check --require-hashes --only-binary :all: \
    --no-deps -r "$WORK/tp-requirements.txt"
}
model() { # KEY VALUE: change what the demo's "model" gets wrong (VALUE is JSON)
  python3 - "$WORK/repo/evals/model/answers.json" "$1" "$2" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
path.write_text(json.dumps({**json.loads(path.read_text()), sys.argv[2]: json.loads(sys.argv[3])}) + "\n")
PY
}
p_run() { # WORKFLOW COMMIT EVENT [OTHER] -> newest run for that commit that is not run OTHER, waiting up to 10 minutes
  local id i
  for i in $(seq 1 60); do
    id=$(gh run list -R "$REPO" --workflow "$1" --event "$3" --commit "$2" --limit 20 --json databaseId \
      --jq "map(select(.databaseId != ${4:-0})) | .[0].databaseId // empty" 2>/dev/null) || id=""
    [ -n "$id" ] && { echo "$id"; return 0; }
    sleep 10
  done
  die "no $1 run for commit $2 appeared within 10 minutes"
}
p_branch() { # BRANCH: create it from HEAD and wait until its push is recorded; sets RUN
  local sha
  sha=$(state_get "branches.$1")
  if [ -z "$sha" ]; then
    g push -q origin "HEAD:refs/heads/$1"
    sha=$(g rev-parse HEAD)
    state_set "branches.$1" "$sha"
  fi
  RUN=$(p_run "${2:-tallylock.yml}" "$sha" push)
  wait_run "$RUN"
}
p_release() { # TAG COMMIT RUN: publish a release at that commit, once, with the files that the check of that run left
  if gh release view "$1" -R "$REPO" --json tagName >/dev/null 2>&1; then return 0; fi
  local dir; dir=$(artifact "$3" "tallylock-$PGATE")
  gh release create "$1" "$dir"/* -R "$REPO" --target "$2" --title "$1" --latest=false \
    --notes "A release with a receipt, for the pull requests of this branch (T-P2)." >/dev/null
}
p_eval() { # FOLDER: the eval in that folder and the lock of its cases, by the README's two commands
  mkdir -p "$WORK/repo/$1/model"
  cp "$PULLS/run_eval.py" "$PULLS/names.json" "$WORK/repo/$1/"
  printf '{"fail": [], "fail_first_attempt": [], "score": 0.8}\n' > "$WORK/repo/$1/model/answers.json"
  if [ -e "$WORK/repo/$1/lock.json" ]; then return 0; fi
  (cd "$WORK/repo" && python3 "$1/run_eval.py" && tp lock new --profile cases-jsonl-v1 --cases-from results.jsonl \
    --name "demo pull request cases" --out "$1/lock.json" && rm results.jsonl)
}
p_plan() { # FOLDER COMMIT FAIL: record the check's own plan of a commit there, with these failing cases; prints its ID
  rm -rf "$1"
  mkdir -p "$1"
  git clone -q "$WORK/repo" "$1"
  git -C "$1" fetch -q "$WORK/repo" "$2"
  git -C "$1" checkout -q --detach "$2"
  (cd "$1" && DEMO_FAIL=$3 tp run --max-attempts 5 --no-tsa --no-anchor --repeat 5 --lock evals/lock.json \
    --import cases-jsonl-v1:results.jsonl -- python3 evals/run_eval.py --seed '{seed}' >/dev/null)
  ls "$1/.tallylock/plans"
}
p_cases() { # EXPRESSION: change n, the list of the case names, and write a new lock by the README's commands
  (cd "$WORK/repo" && python3 -c 'if True:
      import json, sys
      n = json.load(open("evals/names.json", encoding="utf-8"))
      json.dump(eval(sys.argv[1]), open("evals/names.json", "w", encoding="utf-8"), indent=1)' "$1" \
    && rm evals/lock.json && python3 evals/run_eval.py && tp lock new --profile cases-jsonl-v1 \
      --cases-from results.jsonl --name "demo pull request cases" --out evals/lock.json && rm results.jsonl)
}
p_option() { # LINE...: add these lines below "with:" in both jobs of the workflow, as the comment asks for it
  python3 - "$WORK/repo/.github/workflows/tallylock.yml" "$@" <<'PY'
import re, sys
from pathlib import Path
path, added = Path(sys.argv[1]), "".join(f"          {line}\n" for line in sys.argv[2:])
step = r"(?m)^      - uses: TriplePassLabs/tallylock-action(?:/comment)?@.*\n(?:        id: .*\n)?        with:\n"
text, count = re.subn(step, lambda match: match.group() + added, path.read_text(encoding="utf-8"))
if count != 2:
    sys.exit(f"The workflow has {count} such steps.")
path.write_text(text, encoding="utf-8")
PY
}
p_base() { # the base branch of the series, made once
  if [ -n "$(state_get "branches.$PBASE")" ]; then return 0; fi
  local file
  tp_install
  g checkout -q -B "$PBASE" origin/main
  g rm -rq .github/workflows evals
  mkdir -p "$WORK/repo/.github/workflows"
  printf 'results.jsonl\n' >> "$WORK/repo/.gitignore"
  for file in tallylock plain; do
    sed -e "s/ACTION_SHA/$ACTION_SHA/; s/SCENARIO_BASE/$PBASE/g; s/SCENARIO_GATE/$PGATE/g; s/SCENARIO_LEDGER/$LEDGER/g" \
      "$PULLS/$file.yml" > "$WORK/repo/.github/workflows/$file.yml"
  done
  p_eval evals
  g add -A
  g commit -q -m "The pull request scenario: workflow, eval and lock (tallylock-action ${ACTION_SHA:0:12})"
}
p_from() { # BRANCH: start a change from the remote's BRANCH
  g fetch -q origin "refs/heads/$1"
  g checkout -q -B change FETCH_HEAD
}
p_open() { # CASE BASE TITLE: open the case's pull request from HEAD, once; sets PR and HEAD_SHA
  local branch; branch="$PBASE-$(tr "[:upper:]" "[:lower:]" <<<"$1")"
  PR=$(state_get "$1.pr")
  if [ -z "$PR" ]; then
    g push -q --force origin "HEAD:refs/heads/$branch"
    PR=$(gh pr create -R "$REPO" --head "$branch" --base "$2" --title "$1: $3" \
      --body "The live scenario of tallylock-action, case $1. Not to be merged.")
    PR=${PR##*/}
    state_set "$1.pr" "$PR"
    state_set "$1.head" "$(g rev-parse HEAD)"
  fi
  HEAD_SHA=$(state_get "$1.head")
}
p_baseline_run() { # [GATE_SUFFIX]: the run whose artifact was the baseline of the check in RUN, from its gate report
  local gate="$PGATE${1:-}"
  jget "$(artifact "$RUN" "tallylock-$gate")/tallylock-$gate-gate.json" 'str(d["action"]["branch_baseline"]["run"])'
}
p_second() { # TAG: the check in RUN and its comment compared with this release too
  expect "the check compared with the last release too" eq "$(jget "$(artifact "$RUN" "tallylock-$PGATE")/tallylock-$PGATE-gate.json" '(d["anchor"] or {}).get("tag")')" "$1"
  expect "and so did its comment" has "$BODY" "The older release: \`$1\` at commit "
}
p_answer() { # CASE [WORKFLOW]: wait for the run of the case's pull request; sets RUN and BODY
  RUN=$(state_get "$1.run")
  [ -n "$RUN" ] || RUN=$(p_run "${2:-tallylock.yml}" "$HEAD_SHA" pull_request)
  state_set "$1.run" "$RUN"
  wait_run "$RUN" "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)"
  p_comment
}
p_comment() { # [GATE [WORKFLOW_FILE]]: the action's comments on $PR; sets COUNT, COMMENT (the ID) and BODY (without its three hidden lines)
  local file="$WORK/comments-$PR.json"
  gh api "repos/$REPO/issues/$PR/comments?per_page=100" --jq "[.[] | select(.user.login == \"github-actions[bot]\"
    and (.body | startswith(\"<!-- tallylock-action comment: ${1:-$PGATE} -->\"))
    and (.body | contains(\"workflow .github%2Fworkflows%2F${2:-}\")))]" > "$file"
  COUNT=$(jget "$file" 'len(d)')
  COMMENT=$(jget "$file" 'str(d[0]["id"]) if d else ""')
  BODY=$(jget "$file" 'd[0]["body"].replace("\r", "").split("\n", 3)[3] if d else ""')
}
p_no_options() { # delete the variables of T-P7: at its end, and before T-P2, whose times need every run
  local name
  for name in TALLYLOCK_MIN_DETECTABLE TALLYLOCK_REPEAT; do
    gh variable delete "$name" -R "$REPO" >/dev/null 2>&1 || true
  done
}
p_change() { # FILE: the comment's link to that file among the changes of $PR
  printf "[\`%s\`](%s/%s/pull/%s/files#diff-%s)" "$1" "${GITHUB_SERVER_URL:-https://github.com}" "$REPO" "$PR" \
    "$(python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$1")"
}
first_line() { printf '%s\n' "${BODY%%$'\n'*}"; }
says() { eq "$(first_line)" "### TallyLock ($PGATE${2:-}): $1"; }
p_note() { printf '%s\n' "$1" >> "$WORK/repo/README.md"; g commit -q -am "$1"; }
p_close() { gh pr close "$PR" -R "$REPO" >/dev/null 2>&1 || true; }
p_more() { # CASE KEY: push HEAD as the next commit of the case's pull request, once, and wait for its answer
  local branch; branch="$PBASE-$(tr "[:upper:]" "[:lower:]" <<<"$1")"
  if [ -z "$(state_get "$1.$2")" ]; then
    g push -q origin "HEAD:refs/heads/$branch"
    state_set "$1.$2" "$(g rev-parse HEAD)"
  fi
  RUN=$(p_run tallylock.yml "$(state_get "$1.$2")" pull_request)
  wait_run "$RUN"
  p_comment
}
p_no_rules() { # NAME: delete the ruleset of that name, at the end of a case, and at its start when a killed run left one
  local id ids
  ids=$(gh api "repos/$REPO/rulesets" --jq ".[] | select(.name == \"$1\") | .id") ||
    printf '        GitHub did not list the rulesets. Look for "%s" there\n' "$1"
  for id in $ids; do
    gh api -X DELETE "repos/$REPO/rulesets/$id" --silent ||
      printf '        the ruleset "%s" (%s) could not be deleted, so its branch is still locked\n' "$1" "$id"
  done
}
p_rules() { # NAME BRANCH BYPASS [RULE]: a ruleset for one branch that requires the check
  printf '{"name": "%s", "target": "branch", "enforcement": "active", "bypass_actors": %s,
    "conditions": {"ref_name": {"include": ["refs/heads/%s"], "exclude": []}},
    "rules": [{"type": "required_status_checks", "parameters": {"strict_required_status_checks_policy": false,
      "required_status_checks": [{"context": "check"}]}}%s]}' "$1" "$3" "$2" "${4:+, $4}" |
    gh api -X POST "repos/$REPO/rulesets" --input - --silent
}
p_state() { # what GitHub says of $PR: "OPEN true" while it is in a merge queue
  # shellcheck disable=SC2016 # GraphQL's own variables
  gh api graphql -f owner="${REPO%%/*}" -f name="${REPO#*/}" -F number="$PR" -f query='
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) { pullRequest(number: $number) { state isInMergeQueue } } }' \
    --jq '.data.repository.pullRequest | "\(.state) \(.isInMergeQueue)"'
}
p_merged() { gh pr view "$PR" -R "$REPO" --json mergeCommit --jq '.mergeCommit.oid // empty'; }

tp1() { # a baseline of the base branch
  local dir report
  p_base
  p_branch "$PBASE"
  state_set T-P1.run "$RUN"
  dir=$(artifact "$RUN" "tallylock-$PGATE")
  report="$dir/tallylock-$PGATE-gate.json"
  state_set T-P1.plan "$(jget "$report" 'd["candidate"]["plan_id"]')"
  expect "the push run succeeded" eq "$(conclusion "$RUN")" success
  expect "there is no store job, and comment was skipped" eq "$(job_names "$RUN") $(job_field "$RUN" comment conclusion)" "check comment skipped"
  expect "the plan was recorded, not compared" eq "$(jget "$report" 'd["verdict"]')" recorded
  expect "5 runs, the first baseline of this branch" eq "$(jget "$report" '[d["candidate"]["completed"], d["action"]["branch_state"]["state"]]')" '[5, "first"]'
  expect "its timestamp is checked" eq "$(jget "$report" 'd["candidate"]["time"]')" checked
  expect "the run left no artifact for the ledger store" eq "$(artifact_names "$RUN")" "tallylock-$PGATE"
}

tp2() { # no clear change, right after a merge; then right after one whose run takes minutes
  local base="$PBASE-race" merged late report log server="${GITHUB_SERVER_URL:-https://github.com}"
  if [ -z "$(state_get "branches.$base")" ]; then
    p_from "$PBASE"
    p_note "A base branch that gets a merge right before a check (T-P2)."
  fi
  p_branch "$base"
  p_no_options
  if [ -z "$(state_get T-P2.pr)" ]; then
    # The last release has a receipt, as in a repository that has published some, so each check reads that too.
    p_release "$base-v1" "$(state_get "branches.$base")" "$RUN"
    # This merge brings another lock. Its run takes two minutes longer than the check that begins right after it, and
    # the check waits for three.
    if [ -z "$(state_get T-P2.merged)" ]; then
      p_from "$base"
      p_cases '[name for name in n if name != "case-28"]'
      model slow_push 25
      g commit -q -am "One case less, and its lock, right before a check (T-P2)"
      g push -q origin "HEAD:refs/heads/$base"
      state_set T-P2.merged "$(g rev-parse HEAD)"
    fi
    p_from "$base"
    printf '# A line that changes nothing (T-P2).\n' >> "$WORK/repo/evals/run_eval.py"
    p_note "A change that breaks nothing (T-P2)."
  fi
  p_open T-P2 "$base" "a change that breaks nothing"
  p_answer T-P2
  merged=$(p_run tallylock.yml "$(state_get T-P2.merged)" push)
  log=$(job_log "$RUN" check)
  expect "the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "it waited for the run of the merge" has "$log" "The run of the base branch at $(state_get T-P2.merged | cut -c1-8) has not ended. This check waits for its receipt file, for 3 minutes at most."
  expect "until that run had ended" has "$log" "The wait is over."
  expect "and was compared with it" eq "$(p_baseline_run)" "$merged"
  expect "one comment" eq "$COUNT" 1
  expect "it says no clear change, and that the test may have changed" says "no clear change, so this check is green, but this pull request may change the test itself"
  expect "it names the base branch and its commit" has "$BODY" "Tested on top of \`$base\` at $(state_get T-P2.merged | cut -c1-8)."
  expect "it says where the baseline is from: the same run as in the check" has "$BODY" "Before (the baseline): the receipt recorded by this repository's own run on \`$base\` at $(state_get T-P2.merged | cut -c1-8)"
  expect "and it names that run" has "$BODY" "The baseline is from run $merged, started by a push."
  expect "the last release has the lock from before that merge, so it is left out" has "$BODY" "The last release could not be compared with this commit (for example, another lock or too few runs), so it was not used as a second baseline."
  expect "it links to the receipt and the run" has "$BODY" "/actions/runs/$RUN/attempts/1#artifacts"
  expect "it links to the change of the file that the check runs" has "$BODY" "This pull request changes $(p_change evals/run_eval.py), which can be a part of the test. If the test got easier there, the numbers below cannot show it."
  expect "it links to the page that explains it" has "$BODY" "](https://github.com/TriplePassLabs/tallylock-action/blob/v2/COMMENT.md)"
  report=$(artifact "$RUN" "tallylock-$PGATE")
  expect "its receipt file holds every run that its plan allows" eq "$(jget "$(ls "$report"/*.tallylock.json)" '[len(d["ledger"]), __import__("json").loads(d["plan"])["metadata"]["tallylock_plan"]["max_attempts"]]')" '[5, 5]'
  report="$report/tallylock-$PGATE-gate.json"
  expect "a timestamp is not required here, and it is there and checked" eq "$(jget "$report" '[d["policy"]["require_timestamp"], d["candidate"]["time"]]')" '[false, "checked"]'
  p_close
  if [ -z "$(state_get T-P2b.pr)" ]; then
    # The next release has the new lock, so the checks after it compare with that release too.
    p_release "$base-v2" "$(state_get T-P2.merged)" "$merged"
    # The run of the next merge takes longer than the check waits.
    if [ -z "$(state_get T-P2.late)" ]; then
      p_from "$base"
      model slow_push 60
      g commit -q -am "The next merge, whose run takes minutes (T-P2)"
      g push -q origin "HEAD:refs/heads/$base"
      state_set T-P2.late "$(g rev-parse HEAD)"
    fi
    p_from "$base"
    p_note "Another change that breaks nothing (T-P2)."
  fi
  p_open T-P2b "$base" "a change right after a merge whose run takes minutes"
  p_answer T-P2b
  late=$(p_run tallylock.yml "$(state_get T-P2.late)" push)
  if [ "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)" = 1 ]; then
    expect "the second check passed" eq "$(job_field "$RUN" check conclusion)" success
    expect "it waited 3 minutes and went on" has "$(job_log "$RUN" check)" "It is not there yet, so this check goes on without it."
    expect "so it was compared with the run before" eq "$(p_baseline_run)" "$merged"
    p_second "$base-v2"
    expect "the first line says so" says "no clear change, so this check is green, but it was compared with an older run of \`$base\`"
    log="[The check of \`$base\` at $(state_get T-P2.late | cut -c1-8)]($server/$REPO/actions/runs/$late)"
    # The comment can be there before that run has ended, or after it.
    if grep -qF -- "$log had not ended" <<<"$BODY"; then
      expect "the comment says what to do" has "$BODY" "$log had not ended when this comment was written. When it has ended with results, run this check again to be compared with it."
    else
      expect "the comment says what to do" has "$BODY" "$log ended after this check had looked for its baseline. Run this check again to be compared with it."
    fi
    wait_run "$late"
    gh run rerun "$RUN" -R "$REPO"
    sleep 15
    wait_run "$RUN" 2
    p_comment
  fi
  expect "run again, the check was compared with that run" eq "$(p_baseline_run)" "$late"
  p_second "$base-v2"
  expect "and the first line is only the answer" says "no clear change, so this check is green"
  p_close
}

tp3() { # worse
  p_from "$PBASE"
  model fail "$SIX"
  g commit -q -am "Break six cases (T-P3)"
  p_open T-P3 "$PBASE" "six broken cases"
  p_answer T-P3
  expect "the check failed" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the comment job succeeded" eq "$(job_field "$RUN" comment conclusion)" success
  if [ -z "$(state_get T-P4.head)" ]; then
    state_set T-P3.comment "$COMMENT"
    expect "the comment says worse" says "worse, so this check is red"
    expect "it names a broken case" has "$BODY" "- \`case-01\`"
    expect "it was compared with what T-P1's run recorded" eq "$(p_baseline_run)" "$(state_get T-P1.run)"
  fi
}

tp4() { # the comment is updated (goes on with the pull request of T-P3)
  PR=$(state_get T-P3.pr)
  [ -n "$PR" ] || die "run T-P3 first"
  HEAD_SHA=$(state_get T-P4.head)
  if [ -z "$HEAD_SHA" ]; then
    p_from "$PBASE-t-p3"
    model fail '[]'
    g commit -q -am "Fix the six cases (T-P4)"
    g push -q origin "HEAD:refs/heads/$PBASE-t-p3"
    HEAD_SHA=$(g rev-parse HEAD)
    state_set T-P4.head "$HEAD_SHA"
  fi
  p_answer T-P4
  expect "the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "still one comment, the same one" eq "$COUNT $COMMENT" "1 $(state_get T-P3.comment)"
  expect "it now says no clear change" says "no clear change, so this check is green"
  expect "it answers for the new commit" has "$BODY" "This is for commit ${HEAD_SHA:0:8}, as it would be after the merge into \`$PBASE\`."
  expect "it counts the red answer of the earlier commit" has "$BODY" "Earlier checks of this pull request: 1, and it was red."
  p_close
}

tp5() { # a re-run after red
  p_from "$PBASE"
  model fail_first_attempt "$SIX"
  g commit -q -am "Six cases that fail in the first attempt only (T-P5)"
  p_open T-P5 "$PBASE" "a re-run after red"
  p_answer T-P5
  if [ "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)" = 1 ]; then
    expect "the first attempt says worse" says "worse, so this check is red"
    gh run rerun "$RUN" -R "$REPO"
    sleep 15
    wait_run "$RUN" 2
    p_comment
  fi
  expect "one comment" eq "$COUNT" 1
  expect "the second attempt says no clear change" says "no clear change, so this check is green"
  expect "the red answer stays as a line" has "$BODY" "- run $RUN, attempt 1: **failed**"
}

tp6() { # better
  if [ -z "$(state_get "branches.$PBASE-weak")" ]; then
    p_from "$PBASE"
    model fail "$SIX"
    g commit -q -am "A base branch on which six cases fail (T-P6)"
  fi
  p_branch "$PBASE-weak"
  expect "the push of the weak base was recorded" eq "$(conclusion "$RUN")" success
  # The first run of a branch has nothing to be compared with, and "better" against it says so. The second has.
  if [ -z "$(state_get T-P6.second)" ]; then
    p_from "$PBASE-weak"
    p_note "A second push to the weak base (T-P6)."
    g push -q origin "HEAD:refs/heads/$PBASE-weak"
    state_set T-P6.second "$(g rev-parse HEAD)"
  fi
  RUN=$(p_run tallylock.yml "$(state_get T-P6.second)" push)
  wait_run "$RUN"
  expect "and so was the next push" eq "$(conclusion "$RUN")" success
  p_from "$PBASE-weak"
  model fail '[]'
  g commit -q -am "Repair the six cases (T-P6)"
  p_open T-P6 "$PBASE-weak" "six repaired cases"
  p_answer T-P6
  expect "the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "the comment says better" says "better, so this check is green"
  p_close
}

tp7() { # not enough runs
  if [ -z "$(state_get T-P7.run)" ]; then
    trap p_no_options EXIT
    gh variable set TALLYLOCK_MIN_DETECTABLE --body 0.01 -R "$REPO"
    gh variable set TALLYLOCK_REPEAT --body 3 -R "$REPO"
  fi
  p_from "$PBASE"
  p_note "A change that breaks nothing (T-P7)."
  p_open T-P7 "$PBASE" "a loss of 1% must not be missed, and only 3 runs"
  p_answer T-P7
  expect "the check failed" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the comment says not enough runs" says "not enough runs, so this check is red"
  expect "it prints the option that is not the default" has "$BODY" "\`min-detectable: 0.01\`"
  p_close
}

tp8() { # plain scores: worse, then no clear change
  if [ -z "$(state_get "branches.$PBASE-plain")" ]; then
    p_from "$PBASE"
    p_note "The base branch of the plain score (T-P8)."
  fi
  p_branch "$PBASE-plain" plain.yml
  expect "the plain score was recorded" eq "$(conclusion "$RUN")" success
  p_from "$PBASE-plain"
  model score 0.7
  g commit -q -am "A lower score (T-P8)"
  p_open T-P8 "$PBASE-plain" "a lower plain score"
  p_answer T-P8 plain.yml
  p_comment "$PGATE-plain"
  if [ -z "$(state_get T-P8.second)" ]; then
    expect "the check failed" eq "$(job_field "$RUN" check conclusion)" failure
    expect "the comment says worse" says "worse, so this check is red" -plain
    p_from "$PBASE-t-p8"
    model score 0.8
    g commit -q -am "The score as it was (T-P8)"
    g push -q origin "HEAD:refs/heads/$PBASE-t-p8"
    state_set T-P8.second "$(g rev-parse HEAD)"
  fi
  RUN=$(p_run plain.yml "$(state_get T-P8.second)" pull_request)
  wait_run "$RUN"
  p_comment "$PGATE-plain"
  expect "the next commit passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "still one comment" eq "$COUNT" 1
  expect "it says no clear change" says \
    "no clear change, so this check is green" -plain
  expect "and in the fold" has "$BODY" "There was no older one to compare it with."
  p_close
}

tp9() { # a fork pull request
  local login fork
  login=$(gh api user --jq .login)
  fork="$login/${REPO#*/}"
  gh api "repos/$fork" --silent 2>/dev/null || gh repo fork "$REPO" --clone=false --default-branch-only
  for _ in $(seq 1 30); do gh api "repos/$fork" --silent 2>/dev/null && break; sleep 10; done
  PR=$(state_get T-P9.pr)
  if [ -z "$PR" ]; then
    p_from "$PBASE"
    model fail "$SIX"
    g commit -q -am "Six broken cases from a fork (T-P9)"
    g push -q --force "https://github.com/$fork.git" "HEAD:refs/heads/$PBASE-t-p9"
    PR=$(gh pr create -R "$REPO" --head "$login:$PBASE-t-p9" --base "$PBASE" --title "T-P9: a fork pull request" \
      --body "The live scenario of tallylock-action, case T-P9, from a fork. Not to be merged.")
    PR=${PR##*/}
    state_set T-P9.pr "$PR"
    state_set T-P9.head "$(g rev-parse HEAD)"
  fi
  HEAD_SHA=$(state_get T-P9.head)
  p_answer T-P9
  expect "the check ran without a secret and failed, because six cases broke" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the comment job succeeded" eq "$(job_field "$RUN" comment conclusion)" success
  expect "it wrote no comment" eq "$COUNT" 0
  expect "its outputs say blocked, without a comment" has "$(job_log "$RUN" comment)" "The comment job says verdict=blocked url=."
  printf '        read the text by eye in the job summary: %s\n' "$(url_of "$RUN")"
  p_close
}

tp10() { # pushes to the ledger branch
  local base merge first tree="$WORK/tp10-store" made="$WORK/tp10-plans" report="$WORK/tp10-report.json" before weak good other dir
  first=$(state_get T-P1.run)
  base=$(state_get "branches.$PBASE")
  [ -n "$first" ] || die "run T-P1 first"
  p_from "$PBASE"
  model fail "$SIX"
  g commit -q -am "Break six cases (T-P10)"
  p_open T-P10 "$PBASE" "pushes to the ledger branch"
  p_answer T-P10
  if [ "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)" = 1 ]; then
    expect "before any push the comment says worse" says "worse, so this check is red"
    # Everything that somebody who can push a branch would try, in ordinary commits on the store branch: the base
    # commit's own plan with six failing cases, under gate reports with every kind of name and with a run that never
    # existed, good runs in the plan of the pull request's own merge commit, and a merge that hides an older history.
    tp_install
    dir=$(artifact "$first" "tallylock-$PGATE")
    cp "$dir/tallylock-$PGATE-gate.json" "$report"
    dir=$(artifact "$RUN" "tallylock-$PGATE")
    merge=$(jget "$dir/tallylock-$PGATE-gate.json" 'd["context"]["sha"]')
    g fetch -q origin "$merge"
    before=$(store_tip 2>/dev/null) || before=""
    if [ -z "$before" ]; then
      before=$(g commit-tree "$(g mktree </dev/null)" -m "An empty ledger store")
      g push -q origin "$before:refs/heads/$LEDGER"
    fi
    g fetch -q origin "refs/heads/$LEDGER"
    rm -rf "$made" "$tree"
    g worktree prune
    g worktree add -q --detach "$tree" "$before"
    weak=$(p_plan "$made/weak" "$base" "$SIX")
    good=$(p_plan "$made/good" "$merge" '[]')
    tp merge-ledger --from "$made/weak" --into "$tree" --redact >/dev/null
    tp merge-ledger --from "$made/good" --into "$tree" --redact >/dev/null
    python3 - "$report" "$tree/.tallylock/plans" "$PGATE" "$weak" "$first" "$good" "$RUN" <<'PY'
import json, sys
from pathlib import Path
report, plans, gate, weak, first, good, run = sys.argv[1:]
value = json.loads(Path(report).read_text())
for plan, name, run_id in ((weak, f"{first}-1-{gate}", first), (weak, f"0{first}-1-{gate}", first),
                           (weak, f"{first}-01-{gate}", first), (weak, f"{first}-1-x-{gate}", first),
                           (weak, f"999-1-{gate}", "999"), (good, f"{run}-1-{gate}", run)):
    value["candidate"]["plan_id"], value["context"]["run_id"] = plan, run_id
    folder = Path(plans)/plan/"gates"
    folder.mkdir(exist_ok=True)
    (folder/f"{name}.json").write_text(json.dumps(value))
PY
    git -C "$tree" add -A
    git -C "$tree" commit -q -m "Plans planted by hand (T-P10)"
    other=$(git -C "$tree" commit-tree "HEAD^{tree}" -m "Another history (T-P10)")
    other=$(git -C "$tree" commit-tree "HEAD^{tree}" -p HEAD -p "$other" -m "A merge that hides it (T-P10)")
    g push -q origin "$other:refs/heads/$LEDGER"
    g worktree remove --force "$tree"
    expect "the push reached the ledger branch" eq "$(store_tip)" "$other"
    gh run rerun "$RUN" -R "$REPO"
    sleep 15
    wait_run "$RUN" 2
    p_comment
    force_store "$before"
  fi
  dir=$(artifact "$RUN" "tallylock-$PGATE")
  cp "$dir/tallylock-$PGATE-gate.json" "$report"
  expect "after them the same check still fails" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the comment still says worse" says "worse, so this check is red"
  expect "none of the planted runs counts: 5 runs" eq "$(jget "$report" 'd["candidate"]["completed"]')" 5
  expect "and the check saw no plan but its own" has "$(jget "$report" 'd["candidate"]["claim_set"]')" "(1 of 1 in repo)"
  expect "the baseline is still the run of the base branch" eq "$(jget "$report" 'str(d["action"]["branch_baseline"]["run"])') $(jget "$report" 'd["baseline"]["plan_id"]')" "$first $(state_get T-P1.plan)"
  p_close
}

tp11() { # hostile case names
  local html
  p_from "$PBASE"
  model fail "$(python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[30:]))' "$PULLS/names.json")"
  g commit -q -am "Break the cases with hostile names (T-P11)"
  p_open T-P11 "$PBASE" "hostile case names"
  p_answer T-P11
  expect "the comment says worse" says "worse, so this check is red"
  html=$(gh api -H "Accept: application/vnd.github.html+json" "repos/$REPO/issues/comments/$COMMENT" --jq .body_html)
  expect "ten broken cases are listed" eq "$(grep -c '^- `' <<<"$BODY")" 10
  expect "GitHub renders no mention" hasnt "$html" "user-mention"
  expect "and no team mention" hasnt "$html" "team-mention"
  expect "and no image" hasnt "$html" "<img"
  expect "and no link to evil.example" hasnt "$html" 'href="https://evil.example'
  expect "and no link to issue 1" hasnt "$html" "issue-link"
  expect "the names are shown as code" has "$html" "&lt;img src=x onerror=alert(1)&gt;</code>"
  p_close
}

tp12() { # artifacts of the same name from several attempts of one run (goes on with the run of T-P5)
  local list="$WORK/tp12-artifacts.json" job
  RUN=$(state_get T-P5.run)
  PR=$(state_get T-P5.pr)
  [ -n "$RUN" ] || die "run T-P5 first"
  state_set T-P12.run "$RUN"
  p_comment
  gh api "repos/$REPO/actions/runs/$RUN/artifacts?per_page=100" \
    --jq "[.artifacts[] | select(.name == \"tallylock-$PGATE\") | {id, created_at}] | sort_by(.created_at)" > "$list"
  printf '        artifacts named tallylock-%s after two attempts: %s\n' "$PGATE" "$(jget "$list" 'len(d)')"
  if [ "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)" = 2 ]; then
    expect "attempt 2 read its own receipt, not that of attempt 1" hasnt "$BODY" "The receipt is from attempt"
    # Run only the comment job again: its attempt 3 has no check of its own, so the receipt is the one of attempt 2.
    job=$(job_field "$RUN" comment databaseId)
    gh run rerun --job "$job" -R "$REPO"
    sleep 15
    wait_run "$RUN" 3
    p_comment
  fi
  expect "attempt 3, the comment job alone, read the receipt of attempt 2" has "$BODY" "The receipt is from attempt 2 of this run."
  expect "and gave the same answer" says "no clear change, so this check is green"
  expect "still one comment, with both earlier answers" eq "$COUNT $(grep -c "^- run $RUN, attempt [12]: " <<<"$BODY")" "1 2"
  p_close
}

merge_state() { # what GitHub says about merging $PR, once it has worked it out
  local state i
  for i in $(seq 1 30); do
    state=$(gh pr view "$PR" -R "$REPO" --json mergeStateStatus --jq .mergeStateStatus)
    [ "$state" = UNKNOWN ] || break
    sleep 2
  done
  echo "$state"
}
tp13() { # a required check after the base branch changes
  local first second third name="tallylock required check $PBASE" id
  [ -n "$(state_get "branches.$PBASE-weak")" ] || die "run T-P6 first"
  p_no_rules "$name"
  # shellcheck disable=SC2064 # the name of now
  trap "p_no_rules '$name'" EXIT
  id=$(gh api "repos/$REPO/rulesets" --jq ".[] | select(.name == \"$name\") | .id")
  [ -n "$id" ] || id=$(printf '{"name": "%s", "target": "branch", "enforcement": "active",
    "conditions": {"ref_name": {"include": ["refs/heads/%s"], "exclude": []}},
    "rules": [{"type": "required_status_checks", "parameters": {"strict_required_status_checks_policy": false,
      "required_status_checks": [{"context": "check"}]}}]}' "$name" "$PBASE" |
    gh api -X POST "repos/$REPO/rulesets" --input - --jq .id)
  # Against the weak base this change is fine. Against $PBASE it brings the six failing cases along.
  p_from "$PBASE-weak"
  p_note "A change that breaks nothing on the weak base (T-P13)."
  p_open T-P13 "$PBASE-weak" "a base change after green"
  first=$(state_get T-P13.first)
  if [ -z "$first" ]; then
    first=$(p_run tallylock.yml "$HEAD_SHA" pull_request)
    wait_run "$first"
    state_set T-P13.first "$first"
    p_comment
    expect "green on the weak base" says "no clear change, so this check is green"
    gh pr edit "$PR" -R "$REPO" --base "$PBASE" >/dev/null
    state_set T-P13.right_after "$(merge_state)"
  fi
  expect "right after the base change GitHub does not allow the merge" eq "$(state_get T-P13.right_after)" BLOCKED
  second=$(state_get T-P13.run)
  [ -n "$second" ] || second=$(p_run tallylock.yml "$HEAD_SHA" pull_request "$first")
  state_set T-P13.run "$second"
  wait_run "$second"
  p_comment
  expect "the base change ran the check again, and it failed" eq "$(job_field "$second" check conclusion)" failure
  expect "the comment says worse" says "worse, so this check is red"
  expect "it names the new base branch" has "$BODY" "as it would be after the merge into \`$PBASE\`."
  expect "the line of the green check names the old one" has "$BODY" "- run $first, attempt 1, against \`$PBASE-weak\`: passed"
  expect "the green run of the same commit still exists" eq "$(conclusion "$first")" success
  expect "GitHub still does not allow the merge" eq "$(merge_state)" BLOCKED
  expect "an administrator's merge is refused" not gh api -X PUT "repos/$REPO/pulls/$PR/merge" --silent
  # A new title sends the same event. The check must run, not be skipped: GitHub counts a skipped job as a success.
  third=$(state_get T-P13.third)
  if [ -z "$third" ]; then
    gh pr edit "$PR" -R "$REPO" --title "T-P13: a base change after green, with a new title" >/dev/null
    sleep 15
    third=$(p_run tallylock.yml "$HEAD_SHA" pull_request "$second")
    [ "$third" != "$first" ] || { sleep 60; third=$(p_run tallylock.yml "$HEAD_SHA" pull_request "$second"); }
    state_set T-P13.third "$third"
  fi
  wait_run "$third"
  expect "a new title runs the check again, and it stays red" eq "$([ "$third" != "$first" ] && job_field "$third" check conclusion)" failure
  p_close
}

p_no_artifact() { # RUN: delete every artifact of a run
  local id
  for id in $(gh api "repos/$REPO/actions/runs/$1/artifacts?per_page=100" --jq '.artifacts[].id'); do
    gh api -X DELETE "repos/$REPO/actions/artifacts/$id" --silent
  done
}

tp14() { # no baseline is left, then a new one, and then a newer run whose artifact is deleted
  local id server="${GITHUB_SERVER_URL:-https://github.com}"
  if [ -z "$(state_get "branches.$PBASE-gone")" ]; then
    p_from "$PBASE"
    p_note "A base branch whose baseline is deleted (T-P14)."
  fi
  p_branch "$PBASE-gone"
  if [ -z "$(state_get T-P14.deleted)" ]; then
    state_set T-P14.push "$RUN"
    expect "the push was recorded" eq "$(conclusion "$RUN") $(artifact_names "$RUN")" "success tallylock-$PGATE"
    # GitHub drops an expired artifact from its lists, so to the check a deleted one looks the same.
    p_no_artifact "$RUN"
    state_set T-P14.deleted yes
  fi
  p_from "$PBASE-gone"
  p_note "A change that breaks nothing (T-P14)."
  p_open T-P14 "$PBASE-gone" "no baseline is left"
  p_answer T-P14
  if [ "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)" = 1 ]; then
    expect "without a baseline the check fails" eq "$(job_field "$RUN" check conclusion)" failure
    expect "the comment says not compared" says "not compared, so this check is red"
    expect "it says what to do" has "$BODY" "Run this workflow on the base branch (Actions, Run workflow), then run this check again."
    # A manual run makes a new baseline. GitHub's docs want the workflow on the default branch for that. This one is not
    # there, and GitHub ran it all the same (2026-12-22). If it refuses, the push run is run again, which makes one too.
    if gh workflow run tallylock.yml -R "$REPO" --ref "$PBASE-gone"; then
      sleep 15
      id=$(p_run tallylock.yml "$(state_get "branches.$PBASE-gone")" workflow_dispatch)
      wait_run "$id"
    else
      id=$(state_get T-P14.push)
      gh run rerun "$id" -R "$REPO"
      sleep 15
      wait_run "$id" 2
    fi
    state_set T-P14.refresh "$id"
    printf '        the new baseline is from a run of the event: %s\n' "$(gh run view "$id" -R "$REPO" --json event --jq .event)"
    gh run rerun "$RUN" -R "$REPO"
    sleep 15
    wait_run "$RUN" 2
    p_comment
  fi
  expect "with a new baseline the same check passes" eq "$(job_field "$RUN" check conclusion)" success
  expect "the comment says no clear change, and what the new baseline is worth" says \
    "no clear change, so this check is green, but it was compared with a run of \`$PBASE-gone\` that was started by hand"
  expect "it was compared with the new run" eq "$(p_baseline_run)" "$(state_get T-P14.refresh)"
  expect "the red answer stays as a line" has "$BODY" "- run $RUN, attempt 1: **failed**"
  p_close
  # The artifact of a newer run is deleted. An older baseline is there, so the check goes on with that one.
  if [ -z "$(state_get T-P14.newer)" ]; then
    p_from "$PBASE-gone"
    p_note "The next commit of the base branch (T-P14)."
    g push -q origin "HEAD:refs/heads/$PBASE-gone"
    state_set T-P14.newer "$(g rev-parse HEAD)"
  fi
  id=$(p_run tallylock.yml "$(state_get T-P14.newer)" push)
  wait_run "$id"
  if [ -z "$(state_get T-P14.deleted_too)" ]; then
    expect "the next push was recorded" eq "$(conclusion "$id") $(artifact_names "$id")" "success tallylock-$PGATE"
    p_no_artifact "$id"
    state_set T-P14.deleted_too yes
  fi
  p_from "$PBASE-gone"
  p_note "Another change that breaks nothing (T-P14)."
  p_open T-P14b "$PBASE-gone" "the newest baseline is deleted"
  p_answer T-P14b
  expect "the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "it was compared with the run before" eq "$(p_baseline_run)" "$(state_get T-P14.refresh)"
  expect "the first line says so" says "no clear change, so this check is green, but it was compared with an older run of \`$PBASE-gone\` that was started by hand"
  expect "and the fold says how old that one is" has "$BODY" "started by hand, 1 commit older than the base."
  expect "the comment links to the run that has none" has "$BODY" "[The run of \`$PBASE-gone\` at $(state_get T-P14.newer | cut -c1-8)]($server/$REPO/actions/runs/$id), a newer commit, has finished, but GitHub holds no receipt file of it."
  p_close
}

daily_off() { # take the scheduled workflow and its eval off main again
  g fetch -q origin main
  g checkout -q -B main FETCH_HEAD
  if [ -e "$WORK/repo/.github/workflows/scheduled.yml" ]; then
    g rm -rq .github/workflows/scheduled.yml scheduled
    g commit -q -m "Take the scheduled baseline of T-P15 off again"
    push_main
  fi
}
tp15() { # a baseline from a scheduled run
  local run=""
  if [ -z "$(state_get T-P15.run)" ]; then
    trap daily_off EXIT
    tp_install
    p_eval scheduled
    sed -e "s/ACTION_SHA/$ACTION_SHA/; s/SCENARIO_GATE/$PGATE/g" "$PULLS/scheduled.yml" > "$WORK/repo/.github/workflows/scheduled.yml"
    g add -A .github scheduled
    if ! g diff --cached --quiet; then g commit -q -m "A scheduled baseline, for the time of T-P15"; push_main; fi
    state_set T-P15.main "$(g rev-parse HEAD)"
    # Every 5 minutes, says the workflow. GitHub often starts the first run much later.
    for _ in $(seq 1 $((SCHEDULE_MINUTES * 2))); do
      run=$(gh run list -R "$REPO" --workflow scheduled.yml --event schedule --status success --commit "$(state_get T-P15.main)" \
        --limit 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null) || run=""
      [ -z "$run" ] || break
      sleep 30
    done
    [ -n "$run" ] || die "no scheduled run of main succeeded within $SCHEDULE_MINUTES minutes"
    p_note "A change that breaks nothing (T-P15)."
    p_open T-P15 main "a scheduled baseline"
  fi
  PR=$(state_get T-P15.pr)
  HEAD_SHA=$(state_get T-P15.head)
  [ -n "$(state_get T-P15.run)" ] || state_set T-P15.run "$(p_run scheduled.yml "$HEAD_SHA" pull_request)"
  RUN=$(state_get T-P15.run)
  wait_run "$RUN"
  p_comment "$PGATE-daily"
  run=$(p_baseline_run -daily)
  expect "the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "the comment says no clear change" says "no clear change, so this check is green" -daily
  expect "it was compared with a scheduled run of main" eq "$(gh run view "${run:-0}" -R "$REPO" --json event,headBranch --jq '"\(.event) \(.headBranch)"')" "schedule main"
  p_close
}

tp16() { # the run of the base branch is run again
  local list="$WORK/tp16-artifacts.json" dir seen words
  if [ -z "$(state_get "branches.$PBASE-twice")" ]; then
    p_from "$PBASE"
    p_note "A base branch whose run is run again (T-P16)."
  fi
  RUN=$(state_get T-P16.push)
  if [ -z "$RUN" ]; then
    p_branch "$PBASE-twice"
    state_set T-P16.push "$RUN"
  fi
  if [ "$(gh run view "$RUN" -R "$REPO" --json attempt --jq .attempt)" = 1 ]; then
    for seen in $(seq 0 5 120); do
      [ "$(artifact_names "$RUN")" = "tallylock-$PGATE" ] && break
      sleep 5
    done
    printf '        the artifact was in the list %s seconds after the run was done\n' "$seen"
    expect "within a minute" test "$seen" -le 60
    gh run rerun "$RUN" -R "$REPO"
    sleep 15
  fi
  wait_run "$RUN" 2
  gh api "repos/$REPO/actions/runs/$RUN/artifacts?per_page=100" --jq "[.artifacts[] | select(.name == \"tallylock-$PGATE\") | .id]" > "$list"
  printf '        artifacts named tallylock-%s after two attempts: %s\n' "$PGATE" "$(jget "$list" 'len(d)')"
  dir=$(artifact "$RUN" "tallylock-$PGATE")
  printf '        attempt 2 says of itself: %s (its own commit is %s)\n' \
    "$(jget "$dir/tallylock-$PGATE-gate.json" 'd["action"]["branch_state"]')" "$(state_get "branches.$PBASE-twice" | cut -c1-8)"
  words="attempt 2 of run $(state_get T-P16.push), started by hand"
  if [ "$(jget "$list" 'len(d)')" = 2 ]; then words="run $(state_get T-P16.push), started by a push"; fi
  p_from "$PBASE-twice"
  p_note "A change that breaks nothing (T-P16)."
  p_open T-P16 "$PBASE-twice" "the base run was run again"
  p_answer T-P16
  expect "the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "the comment says which attempt it used and who started it" has "$BODY" "The baseline is from $words."
  [[ "$words" == *" started by a push" ]] || expect "and so does the first line" says \
    "no clear change, so this check is green, but it was compared with a run of \`$PBASE-twice\` that was started by hand"
  p_close
}
tp17() { # the newest run of the base branch is run again with a weak draw
  local list="$WORK/tp17-artifacts.json" first second dir
  if [ -z "$(state_get "branches.$PBASE-again")" ]; then
    p_from "$PBASE"
    p_note "A base branch with a good run (T-P17)."
  fi
  p_branch "$PBASE-again"
  first=$RUN
  if [ -z "$(state_get T-P17.second)" ]; then
    p_from "$PBASE-again"
    model fail_second_attempt "$SIX"
    g commit -q -am "The next commit: six cases fail when its run is run again (T-P17)"
    g push -q origin "HEAD:refs/heads/$PBASE-again"
    state_set T-P17.second "$(g rev-parse HEAD)"
  fi
  second=$(p_run tallylock.yml "$(state_get T-P17.second)" push)
  if [ "$(gh run view "$second" -R "$REPO" --json attempt --jq .attempt)" = 1 ]; then
    wait_run "$second"
    dir=$(artifact "$second" "tallylock-$PGATE")
    expect "the next push is fine" eq "$(jget "$dir/tallylock-$PGATE-gate.json" 'd["action"]["branch_state"]["state"]')" fine
    gh run rerun "$second" -R "$REPO"
    sleep 15
  fi
  wait_run "$second" 2
  gh api "repos/$REPO/actions/runs/$second/artifacts?per_page=100" --jq "[.artifacts[] | select(.name == \"tallylock-$PGATE\") | .id]" > "$list"
  printf '        artifacts named tallylock-%s after two attempts: %s\n' "$PGATE" "$(jget "$list" 'len(d)')"
  p_from "$PBASE-again"
  model fail "$SIX"
  g commit -q -am "Break the same six cases (T-P17)"
  p_open T-P17 "$PBASE-again" "the same six cases break"
  p_answer T-P17
  expect "the check failed" eq "$(job_field "$RUN" check conclusion)" failure
  if [ "$(jget "$list" 'len(d)')" = 1 ]; then
    expect "it was compared with the older push" eq "$(p_baseline_run)" "$first"
    expect "the comment says worse" says "worse, so this check is red, and it was compared with an older run of \`$PBASE-again\`"
    expect "it says which run was passed over" has "$BODY" \
      "A newer baseline was passed over: attempt 2 of run $second, at $(state_get T-P17.second | cut -c1-8). It was started by hand and had itself got worse."
  else
    expect "GitHub still lists attempt 1, so it was compared with that" eq "$(p_baseline_run)" "$second"
    expect "the comment says worse" says "worse, so this check is red"
  fi
  p_close
}

tp18() { # two cases are added, then one is removed
  local base="$PBASE-cases" first second dir
  if [ -z "$(state_get "branches.$base")" ]; then
    p_from "$PBASE"
    p_note "A base branch whose cases change (T-P18)."
  fi
  p_branch "$base"
  first=$RUN
  if [ -z "$(state_get T-P18.pr)" ]; then
    p_from "$base"
    p_cases 'n + ["case-41", "case-42"]'
    g commit -q -am "Two more cases, and their lock (T-P18)"
  fi
  p_open T-P18 "$base" "two more cases"
  p_answer T-P18
  expect "with new cases the check passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "the comment says that the check itself changed" says "no clear change, so this check is green, but this pull request changes the check itself"
  expect "the old cases were compared with the run of the old lock" eq "$(p_baseline_run)" "$first"
  expect "and the new ones are counted" has "$BODY" "2 cases are new in the candidate's lock and passed 10 of 10 times."
  expect "the changed file of check-files is named" has "$BODY" "This pull request changes $(p_change evals/names.json), which can be a part of the test."
  if [ -z "$(state_get T-P18.second)" ]; then
    g push -q origin "$HEAD_SHA:refs/heads/$base"
    state_set T-P18.second "$HEAD_SHA"
  fi
  second=$(p_run tallylock.yml "$HEAD_SHA" push)
  wait_run "$second"
  dir=$(artifact "$second" "tallylock-$PGATE")
  expect "the push that merged them is fine" eq "$(jget "$dir/tallylock-$PGATE-gate.json" 'd["action"]["branch_state"]["state"]')" fine
  if [ -z "$(state_get T-P18b.pr)" ]; then
    p_from "$base"
    p_cases '[name for name in n if name != "case-42"]'
    g commit -q -am "One case less, and its lock (T-P18)"
  fi
  p_open T-P18b "$base" "a case less"
  p_answer T-P18b
  expect "with a case less the check failed" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the comment says not compared" says "not compared, so this check is red, and this pull request changes the check itself"
  expect "and it says what changed" has "$BODY" "1 case is gone"
  expect "and names the case" has "$BODY" "- \`case-42\`"
  p_close
}

p_queue() { # CASE: put $PR into the merge queue of $PBASE-queue, wait for the queue's check and for GitHub to act on it
  local i
  RUN=$(state_get "$1.queue")
  if [ -z "$RUN" ]; then
    for i in $(seq 1 12); do
      # When this script died here before, the pull request is in the queue already, or merged.
      [ "$(p_state)" = "OPEN false" ] || break
      # shellcheck disable=SC2016 # GraphQL's own variable
      gh api graphql --silent -f id="$(gh pr view "$PR" -R "$REPO" --json id --jq .id)" -f query='
        mutation($id: ID!) { enqueuePullRequest(input: {pullRequestId: $id}) { clientMutationId } }' && break
      [ "$i" != 12 ] || die "GitHub does not take pull request $PR into the merge queue"
      sleep 10
    done
    for i in $(seq 1 60); do
      RUN=$(gh run list -R "$REPO" --workflow tallylock.yml --event merge_group --limit 20 --json databaseId,headBranch \
        --jq "map(select(.headBranch | startswith(\"gh-readonly-queue/$PBASE-queue/pr-$PR-\"))) | .[0].databaseId // empty")
      [ -z "$RUN" ] || break
      sleep 10
    done
    [ -n "$RUN" ] || die "the merge queue started no run for pull request $PR within 10 minutes"
    state_set "$1.queue" "$RUN"
  fi
  wait_run "$RUN"
  for i in $(seq 1 30); do
    [[ "$(p_state)" == *" true" ]] || break
    sleep 10
  done
}
tp19() { # a merge queue with the required check
  local base="$PBASE-queue" report queue rules="tallylock merge queue $PBASE-queue"
  p_no_rules "$rules"
  # shellcheck disable=SC2064 # the name of now
  trap "p_no_rules '$rules'" EXIT
  if [ -z "$(state_get "branches.$base")" ]; then
    p_from "$PBASE"
    p_note "A base branch with a merge queue (T-P19)."
  fi
  p_branch "$base"
  queue=$RUN
  expect "the push was recorded" eq "$(conclusion "$RUN")" success
  p_rules "$rules" "$base" '[]' '{"type": "merge_queue", "parameters": {
    "merge_method": "MERGE", "grouping_strategy": "ALLGREEN", "min_entries_to_merge": 1, "max_entries_to_merge": 5,
    "min_entries_to_merge_wait_minutes": 0, "max_entries_to_build": 5, "check_response_timeout_minutes": 30}}'
  p_from "$base"
  p_note "A change that breaks nothing (T-P19)."
  p_open T-P19a "$base" "a change for the merge queue"
  p_answer T-P19a
  expect "the pull request's own check passed" eq "$(job_field "$RUN" check conclusion)" success
  p_queue T-P19a
  state_set T-P19.run "$RUN"
  report="$(artifact "$RUN" "tallylock-$PGATE")/tallylock-$PGATE-gate.json"
  expect "the check of the queue's commit passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "its event was merge_group, and it compared" eq "$(jget "$report" '[d["context"]["event"], d["verdict"], d["claims"]["pass_rate"]]')" '["merge_group", "pass", "not_worse"]'
  expect "with the run of the base branch" eq "$(p_baseline_run)" "$queue"
  expect "the comment job was skipped there" eq "$(job_field "$RUN" comment conclusion)" skipped
  expect "GitHub merged the pull request" eq "$(p_state)" "MERGED false"
  RUN=$(p_run tallylock.yml "$(p_merged)" push)
  wait_run "$RUN"
  report="$(artifact "$RUN" "tallylock-$PGATE")/tallylock-$PGATE-gate.json"
  expect "the queue's push recorded the next baseline" eq "$(conclusion "$RUN") $(jget "$report" 'd["action"]["branch_state"]["state"]')" "success fine"
  # The second one is green alone and breaks six cases in the queue, as a change can that meets another one there.
  p_from "$base"
  model fail_in_queue "$SIX"
  g commit -q -am "Six cases that fail in the merge queue only (T-P19)"
  p_open T-P19b "$base" "a change that breaks six cases in the merge queue"
  p_answer T-P19b
  expect "the second pull request's own check passed" eq "$(job_field "$RUN" check conclusion)" success
  p_queue T-P19b
  report="$(artifact "$RUN" "tallylock-$PGATE")/tallylock-$PGATE-gate.json"
  expect "in the queue its check failed" eq "$(job_field "$RUN" check conclusion)" failure
  expect "because it is worse" has "$(jget "$report" '" ".join(item["code"] for item in d["reasons"] if item["severity"] == "block")')" claim_worse
  expect "GitHub took it out of the queue and did not merge it" eq "$(p_state)" "OPEN false"
  p_close
}

tp20() { # an eval that gives no results on the base branch: a harmless change, two repairs, and the way back
  local base="$PBASE-dead" server="${GITHUB_SERVER_URL:-https://github.com}" none='[]' all='[1, 2, 3, 4, 5]' dead good
  local wrong="the results file \`results.jsonl\` was missing, was older than the run, or could not be read." report
  local rules="tallylock required check $PBASE-dead"
  p_no_rules "$rules"
  # shellcheck disable=SC2064 # the name of now
  trap "p_no_rules '$rules'" EXIT
  if [ -z "$(state_get "branches.$base")" ]; then
    p_from "$PBASE"
    model die "$all"
    p_option 'max-failed-runs: 5' 'on-lock-change: accept' 'on-tolerance-widen: accept' \
      'allow-unknown: pass_rate,cost,interventions'
    g commit -q -am "A base branch whose eval gives no results, and options that let more through (T-P20)"
  fi
  p_branch "$base"
  dead=$RUN
  report="$(artifact "$RUN" "tallylock-$PGATE")/tallylock-$PGATE-gate.json"
  expect "the run of the base branch failed" eq "$(conclusion "$RUN")" failure
  expect "for that reason, and its files are there all the same" eq "$(jget "$report" '[d["verdict"], [item["code"] for item in d["reasons"] if item["severity"] == "block"]]')" '["blocked", ["no_results"]]'
  # A change that has nothing to do with it.
  p_from "$base"
  p_note "A change that breaks nothing, while the base branch gives no results (T-P20)."
  p_open T-P20 "$base" "a harmless change on a base branch without results"
  p_answer T-P20
  if [ -z "$(state_get T-P20.second)" ]; then
    expect "without results the check failed, whatever the options say" eq "$(job_field "$RUN" check conclusion)" failure
    expect "the first line says so" says "no results from any of the 5 runs, so this check is red"
    expect "the comment says what was wrong" has "$BODY" "In 5 of 5 runs, $wrong"
    expect "it says that the base branch has the same trouble, and what helps" has "$BODY" "[The check of \`$base\` at $(state_get "branches.$base" | cut -c1-8)]($server/$REPO/actions/runs/$dead) gave no results either, so the cause may not be in this pull request. If \`$base\` is broken, it has to be repaired first. Then bring your branch up to date (merge \`$base\` into it). Running this check again would only test the old \`$base\` again."
    expect "it links to the log of the check job" has "$BODY" "Next: open [the log of this check]($server/$REPO/actions/runs/$RUN/job/$(job_field "$RUN" check databaseId)). It says for each run what was wrong."
    expect "and it does not send its reader to push again" hasnt "$BODY" "Repair it and push again"
    report=$(job_log "$RUN" check)
    expect "that log ends with the reason" has "$report" "TallyLock release check: blocked, no results from any of the 5 candidate runs."
    expect "and with the last words of the first run" has "$report" "Run 1 of 5 gave no results. The last lines of its error output:"
    expect "of the eval itself" has "$report" "    The eval got no answer, so it stops before it writes a result."
    expect "the comment lists the options" has "$BODY" "\`max-failed-runs: 5\`"
  fi
  p_rules "$rules" "$base" \
    '[{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "pull_request"},
      {"actor_id": 1, "actor_type": "OrganizationAdmin", "bypass_mode": "pull_request"}]'
  if [ -z "$(state_get T-P20b.pr)" ]; then
    p_from "$base"
    model die "$none"
    g commit -q -am "Repair the eval (T-P20)"
  fi
  p_open T-P20b "$base" "the repair of the eval"
  p_answer T-P20b
  expect "the check of the repair failed" eq "$(job_field "$RUN" check conclusion)" failure
  expect "because the base branch has no results" says "\`$base\` has no usable results, so this check is red"
  expect "the comment links to that run" has "$BODY" "No run gave results in [the check of \`$base\` at $(state_get "branches.$base" | cut -c1-8)]($server/$REPO/actions/runs/$dead), and GitHub holds no older baseline that can be used."
  expect "it says who can merge the repair, and names no option" has "$BODY" "If this pull request is itself the repair, somebody who may bypass the check merges it."
  expect "none at all" hasnt "$BODY" "on-no-baseline"
  if [ -z "$(state_get T-P20b.merged)" ]; then
    expect "GitHub does not merge it for everybody" eq "$(merge_state)" BLOCKED
    gh api -X PUT "repos/$REPO/pulls/$PR/merge" -f merge_method=merge --silent
    state_set T-P20b.merged "$(p_merged)"
  fi
  expect "somebody who may bypass the check merged it" eq "$(p_state)" "MERGED false"
  p_no_rules "$rules"
  RUN=$(p_run tallylock.yml "$(state_get T-P20b.merged)" push)
  wait_run "$RUN"
  good=$RUN
  expect "and the push recorded a baseline" eq "$(conclusion "$RUN")" success
  # The harmless change, brought up to date as its comment says.
  if [ -z "$(state_get T-P20.second)" ]; then
    p_from "$PBASE-t-p20"
    g fetch -q origin "refs/heads/$base"
    g merge -q --no-edit -m "Bring the branch up to date (T-P20)" FETCH_HEAD
  fi
  PR=$(state_get T-P20.pr)
  p_more T-P20 second
  expect "brought up to date, the harmless change passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "and its comment says only that" says "no clear change, so this check is green"
  expect "it was compared with the run of the repair" eq "$(p_baseline_run)" "$good"
  p_close
  # The next commit of the base branch has no results again. This time an older baseline is there.
  if [ -z "$(state_get T-P20.again)" ]; then
    p_from "$base"
    model die "$all"
    g commit -q -am "The next commit gives no results again (T-P20)"
    g push -q origin "HEAD:refs/heads/$base"
    state_set T-P20.again "$(g rev-parse HEAD)"
  fi
  dead=$(p_run tallylock.yml "$(state_get T-P20.again)" push)
  wait_run "$dead"
  expect "its run failed" eq "$(conclusion "$dead")" failure
  p_from "$base"
  model die "$none"
  g commit -q -am "Repair the eval again (T-P20)"
  p_open T-P20c "$base" "the second repair of the eval"
  p_answer T-P20c
  expect "now the check of the repair passed" eq "$(job_field "$RUN" check conclusion)" success
  expect "the first line says which baseline it had" says "no clear change, so this check is green, but it was compared with an older run of \`$base\`"
  expect "it was compared with the run before the one without results" eq "$(p_baseline_run)" "$good"
  expect "and the comment says why" has "$BODY" "No run gave results in [the check of \`$base\` at $(state_get T-P20.again | cut -c1-8)]($server/$REPO/actions/runs/$dead), so the baseline is an older one, from 1 commit before it."
  p_close
}

tp21() { # a partial outage: 2 of 5 runs give no results, then 3
  local wrong="the results file \`results.jsonl\` was missing, was older than the run, or could not be read."
  local place="add this line under \`with:\` in the jobs \`check\` and \`comment\` of \`.github/workflows/tallylock.yml\`:"
  p_from "$PBASE"
  model die '[1, 2]'
  g commit -q -am "An outage in two of the five runs (T-P21)"
  p_open T-P21 "$PBASE" "a partial outage"
  p_answer T-P21
  if [ -z "$(state_get T-P21.second)" ]; then
    expect "with 3 of 5 runs the check failed" eq "$(job_field "$RUN" check conclusion)" failure
    expect "the first line says that its answer is not the reason" says "no clear change, but this check is red for another reason"
    expect "the comment says what was wrong in the two" has "$BODY" "In 2 of 5 runs now, $wrong"
    expect "it says where the line goes that lets them pass" has "$BODY" "$place"
    expect "and has the line" has "$BODY" $'```yaml\nmax-failed-runs: 2\n```'
    p_from "$PBASE-t-p21"
    p_option 'max-failed-runs: 2'
    g commit -q -am "Let two failed runs pass, as the comment says (T-P21)"
  fi
  p_more T-P21 second
  if [ -z "$(state_get T-P21.third)" ]; then
    expect "with that line the check passed" eq "$(job_field "$RUN" check conclusion)" success
    expect "the first line says so" says "no clear change, so this check is green, but this pull request changes the check itself"
    expect "the comment still says that two runs failed" has "$BODY" "In 2 of 5 runs now, $wrong"
    p_from "$PBASE-t-p21"
    model die '[1, 2, 3]'
    g commit -q -am "An outage in three of the five runs (T-P21)"
  fi
  p_more T-P21 third
  state_set T-P21.run "$RUN"
  expect "with 2 of 5 runs the check failed, although the option is still there" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the first line says why" says "only 2 of the 5 runs gave results, so this check is red"
  expect "and no higher number is advised" hasnt "$BODY" "max-failed-runs: 3"
  expect "it counts the earlier checks" has "$BODY" "Earlier checks of this pull request: 2, and 1 was red."
  p_close
}

tp22() { # a line that accepts one lock
  local base="$PBASE-lock" line other
  if [ -z "$(state_get "branches.$base")" ]; then
    p_from "$PBASE"
    p_note "A base branch whose lock changes (T-P22)."
  fi
  p_branch "$base"
  if [ -z "$(state_get T-P22.pr)" ]; then
    p_from "$base"
    p_cases '[name for name in n if name != "case-30"]'
    g commit -q -am "One case less, and its lock (T-P22)"
  fi
  p_open T-P22 "$base" "a lock with a case less"
  p_answer T-P22
  if [ -z "$(state_get T-P22.second)" ]; then
    expect "with a case less the check failed" eq "$(job_field "$RUN" check conclusion)" failure
    line=$(grep -m1 '^on-lock-change: accept:' <<<"$BODY") || line=""
    expect "the comment has a line that accepts this lock" test "${#line}" = 87
    expect "and says where it goes" has "$BODY" "add this line under \`with:\` in the jobs \`check\` and \`comment\` of \`.github/workflows/tallylock.yml\`:"
    p_from "$PBASE-t-p22"
    p_option "$line"
    g commit -q -am "Accept this lock, as the comment says (T-P22)"
  fi
  p_more T-P22 second
  if [ -z "$(state_get T-P22.third)" ]; then
    expect "with that line the check passed" eq "$(job_field "$RUN" check conclusion)" success
    expect "and nothing was compared" says "not compared, but this check is green, and this pull request changes the check itself"
    p_from "$PBASE-t-p22"
    p_cases '[name for name in n if name != "case-29"]'
    g commit -q -am "Another case less, and the same line (T-P22)"
  fi
  p_more T-P22 third
  state_set T-P22.run "$RUN"
  expect "the next lock is not accepted by it" eq "$(job_field "$RUN" check conclusion)" failure
  expect "the first line says that nothing was compared" says "not compared, so this check is red, and this pull request changes the check itself"
  expect "the comment says why" has "$BODY" "The option on-lock-change accepts another lock than this one."
  expect "and which line to change" has "$BODY" "change the line with \`on-lock-change\` in the jobs \`check\` and \`comment\` of \`.github/workflows/tallylock.yml\` to this one:"
  other=$(grep -m1 '^on-lock-change: accept:' <<<"$BODY") || other=""
  expect "and has the line of the new lock" test "${#other}" = 87
  p_close
}

tp23() { # a second workflow file with the same name, whose lock is not there; then with its lock; then with its own name
  local flow="$WORK/repo/.github/workflows" lock=evals/prices-lock.json own copy one two said write version fence='```'
  write="tallylock lock new --profile 'cases-jsonl-v1' --cases-from 'results.jsonl' --name '$PGATE' --out '$lock'"
  if [ -z "$(state_get T-P23.pr)" ]; then
    p_from "$PBASE"
    sed -e 's/^name: .*/name: Prices/; s#lock: evals/lock.json#lock: evals/prices-lock.json#' "$flow/tallylock.yml" > "$flow/prices.yml"
    g add -A
    g commit -q -m "A second check, copied from the first, with its name and a lock that nobody wrote (T-P23)"
  fi
  p_open T-P23 "$PBASE" "a second check with the same name"
  if [ -z "$(state_get T-P23.lock)" ]; then
    p_answer T-P23
    own=$RUN
    copy=$(p_run prices.yml "$HEAD_SHA" pull_request)
    wait_run "$copy"
    expect "the first check passed, and the copy failed" eq "$(job_field "$own" check conclusion) $(job_field "$copy" check conclusion)" "success failure"
    p_comment "$PGATE" prices.yml
    two=$BODY
    p_comment "$PGATE" tallylock.yml
    one=$BODY
    p_comment
    expect "each workflow file has a comment of its own" eq "$COUNT" 2
    said="Two workflow files use the name \`$PGATE\` for a TallyLock check: \`prices.yml\` and \`tallylock.yml\`. Give each a name of its own: the input \`name\`, in the step of the check and in the step of its comment."
    expect "that of the first check says that the names are the same" has "$one" "$said"
    BODY=$one
    expect "the first check is green" says "no clear change, so this check is green"
    expect "it names the other workflow file, and why to look at it" has "$BODY" "This pull request also changes $(p_change .github/workflows/prices.yml), which this check's workflow file does not name. A workflow can write comments and delete artifacts, so look at that change too."
    BODY=$two
    expect "the copy has no answer" says "no answer, and this check is red, and this pull request changes the check itself"
    expect "right below that it says that the names are the same" eq "$(sed -n '/^### TallyLock/,$p' <<<"$BODY" | sed -n 3p)" "$said"
    expect "it says why, and what to do" has "$BODY" "The check stopped before it ran your eval. There is no file \`$lock\` at the tested commit. If the lock has another name, correct \`lock:\` in the workflow file. If there is none yet, run your eval once, write a lock with these commands, and commit it in this pull request:"
    version=$(jget "$(artifact "$own" "tallylock-$PGATE")/tallylock-$PGATE-gate.json" 'd["tallylock_version"]')
    expect "the commands: the TallyLock that the action ran, and this lock" eq "$(sed -n "/^${fence}sh\$/,/^$fence\$/p" <<<"$BODY")" "${fence}sh"$'\n'"pipx install --force 'tallylock==$version'"$'\n'"$write"$'\n'"$fence"
    # A person runs them now, and commits the lock. The version in the scenario's own folder is the same.
    p_from "$PBASE-t-p23"
    (cd "$WORK/repo" && PATH="$WORK/tp-venv/bin:$PATH" && python3 evals/run_eval.py && sh -ec "$write" && rm results.jsonl) >/dev/null
    g add "$lock"
    g commit -q -m "The lock of the second check, as its comment says (T-P23)"
  fi
  p_more T-P23 lock
  copy=$(p_run prices.yml "$(state_get T-P23.lock)" pull_request)
  wait_run "$copy"
  p_comment "$PGATE" prices.yml
  expect "with that lock the second check is green" eq "$(job_field "$copy" check conclusion)" success
  expect "and there is nothing to compare it with" says "nothing to compare with yet, so this check is green"
  if [ -z "$(state_get T-P23.names)" ]; then
    p_from "$PBASE-t-p23"
    sed "s/^\( *name:\) $PGATE\$/\1 $PGATE-prices/" "$flow/prices.yml" > "$WORK/prices.yml"
    cp "$WORK/prices.yml" "$flow/prices.yml"
    g commit -q -am "A name of its own for the second check (T-P23)"
  fi
  p_more T-P23 names
  own=$RUN
  copy=$(p_run prices.yml "$(state_get T-P23.names)" pull_request)
  wait_run "$copy"
  p_comment "$PGATE" tallylock.yml
  expect "with two names the first check goes on in its own comment" has "$BODY" "/actions/runs/$own/attempts/1)"
  expect "which counts its own earlier checks" has "$BODY" "Earlier checks of this pull request: 2, and both were green."
  expect "and speaks no more of one name" hasnt "$BODY" "workflow files use the name"
  p_comment "$PGATE" prices.yml
  expect "the old comment of the second check says so" says "this comment is out of date"
  expect "it says why" has "$BODY" "\`prices.yml\` has no check with the name \`$PGATE\` any more. The newest answers stand in the other comments."
  expect "it still counts what it had" has "$BODY" "Earlier checks of this pull request: 2, and 1 was green. 1 gave no answer."
  p_comment "$PGATE-prices" prices.yml
  expect "the second check has one comment with its new name" eq "$COUNT" 1
  expect "with its new answer" says "nothing to compare with yet, so this check is green" -prices
  p_close
  state_set T-P23.run "$copy"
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
TL_CASES=(T-L1:tl1 T-L2:tl2 T-L3:tl3 T-L4:tl4 T-L5:tl5 T-L7:tl7)
P_CASES=(T-P1:tp1 T-P2:tp2 T-P3:tp3 T-P4:tp4 T-P5:tp5 T-P6:tp6 T-P7:tp7 T-P8:tp8 T-P9:tp9 T-P10:tp10 T-P11:tp11 T-P12:tp12
  T-P13:tp13 T-P14:tp14 T-P15:tp15 T-P16:tp16 T-P17:tp17 T-P18:tp18 T-P19:tp19 T-P20:tp20 T-P21:tp21 T-P22:tp22
  T-P23:tp23)
wanted=${1:-all}
# all: T-6 to T-15. signed: T-L1 to T-L7 (no T-L6), in a series of their own (SERIES=N, see the header).
# pulls: T-P1 to T-P23, in a series of their own too.
if [ "$wanted" = signed ] || [[ "$wanted" == T-L* ]]; then group=("${TL_CASES[@]}");
elif [ "$wanted" = pulls ] || [[ "$wanted" == T-P* ]]; then group=("${P_CASES[@]}")
else group=("${CASES[@]}"); fi
selected=()
for item in "${group[@]}"; do
  if [[ " all signed pulls " == *" $wanted "* ]] || [ "$wanted" = "${item%%:*}" ]; then selected+=("$item"); fi
done
[ "${#selected[@]}" -gt 0 ] || die "unknown case $wanted: use all, T-6 to T-15, signed, T-L1 to T-L5, T-L7, pulls, or T-P1 to T-P23"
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
for item in "${group[@]}"; do
  result=$(state_get "${item%%:*}.result")
  printf '%-6s %-7s %s\n' "${item%%:*}" "${result:-not run}" "$(state_get "${item%%:*}.url")"
done
for item in "${selected[@]}"; do
  [ "$(state_get "${item%%:*}.result")" = PASS ] || status=1
done
exit "$status"
