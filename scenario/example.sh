#!/usr/bin/env bash
# The public example of this repository. The branch `example` holds the files of the folder example/: a small support
# assistant, its eval, the lock and the pull request workflow. Two pull requests against that branch stay open, so that
# everybody can read what the check writes: "Trim the prompt" breaks three cases, "Soften the tone" breaks none. A
# ruleset for that branch alone requires the check, so GitHub blocks the merge of the first one.
#
# Needs gh and git, and in the environment:
#   GH_TOKEN    a token with admin rights on the repository and the workflow scope. This script hands it to gh and git
#               only through the environment and never prints it.
#   ACTION_SHA  the 40-hex commit of TriplePassLabs/tallylock-action v2.1.7.
# Optional: REPO (default TriplePassLabs/tallylock-action-demo) and WORK (local folder, default under TMPDIR).
#
#   bash scenario/example.sh
#
# It takes the committed files of example/ and commits as the author that this clone names. It can run again at any
# time: what is right already stays as it is. A branch with other files gets one commit more and never a forced push,
# and an open pull request is used again, so the two links stay the same. The comment stays too: the check of the new
# commit updates it, and it counts the answers before.
set -euo pipefail
REPO=${REPO:-TriplePassLabs/tallylock-action-demo}
WORK=${WORK:-${TMPDIR:-/tmp}/tallylock-action-demo-example}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BASE=example
RULES="the check of the branch $BASE"
export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for tool in gh git; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
: "${GH_TOKEN:?Set GH_TOKEN in the environment. This script never prints it.}"
[[ "${ACTION_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || die "Set ACTION_SHA to the 40-hex commit of tallylock-action v2.1.7"
git -C "$ROOT" diff --quiet HEAD -- example LICENSE || die "example/ has changes that are not committed"
mkdir -p "$WORK"

# git through gh's credential helper, so the token stays in the environment.
g() { git -C "$WORK/repo" -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }

FAILS=0
expect() {
  local what=$1
  shift
  if "$@"; then printf '  ok    %s\n' "$what"; else printf '  FAIL  %s\n' "$what"; FAILS=$((FAILS + 1)); fi
}
eq() { [ "$1" = "$2" ] || { printf '        expected [%s], got [%s]\n' "$2" "$1"; return 1; }; }
has() { grep -qF -- "$2" <<<"$1" || { printf '        [%s] not found\n' "$2"; return 1; }; }

files() { # EDIT: the files of a branch, with this change of the prompt; sets TREE, the ID of their tree
  rm -rf "$WORK/files"
  mkdir -p "$WORK/files"
  git -C "$ROOT" archive HEAD:example | tar -x -C "$WORK/files"
  git -C "$ROOT" show HEAD:LICENSE > "$WORK/files/LICENSE"
  git -C "$ROOT" show HEAD:example/.github/workflows/tallylock.yml | sed "s/ACTION_SHA/$ACTION_SHA/" \
    > "$WORK/files/.github/workflows/tallylock.yml"
  git -C "$ROOT" show HEAD:example/evals/prompt.txt | sed "$1" > "$WORK/files/evals/prompt.txt"
  rm -f "$WORK/index"
  GIT_INDEX_FILE=$WORK/index git --git-dir="$WORK/repo/.git" --work-tree="$WORK/files" add -A -f .
  TREE=$(GIT_INDEX_FILE=$WORK/index git --git-dir="$WORK/repo/.git" write-tree)
}
rules() { # active|disabled: switch the ruleset of $BASE there; an active one is made when there is none
  local have
  have=$(gh api "repos/$REPO/rulesets?per_page=100" \
    --jq ".[] | select(.name == \"$RULES\") | \"\(.id) \(.enforcement)\"")
  if [ -z "$have" ] && [ "$1" = active ]; then
    # 15368 is GitHub Actions. There is no bypass, so nobody merges the red one by mistake.
    printf '{"name": "%s", "target": "branch", "enforcement": "active",
      "conditions": {"ref_name": {"include": ["refs/heads/%s"], "exclude": []}},
      "rules": [{"type": "required_status_checks", "parameters": {"strict_required_status_checks_policy": false,
        "required_status_checks": [{"context": "check", "integration_id": 15368}]}}]}' "$RULES" "$BASE" |
      gh api -X POST "repos/$REPO/rulesets" --input - --silent
  elif [ -n "$have" ] && [ "${have#* }" != "$1" ]; then
    gh api -X PUT "repos/$REPO/rulesets/${have%% *}" -f enforcement="$1" --silent
  fi
}
branch() { # NAME TREE MESSAGE [BASE_COMMIT]: bring the remote's branch to these files, on top of the base; sets SHA
  local old message=$3 parents=() behind=${4:-}
  old=$(g ls-remote origin "refs/heads/$1" | cut -f1)
  if [ -n "$old" ]; then
    g fetch -q origin "refs/heads/$1"
    if [ -n "$behind" ] && g merge-base --is-ancestor "$behind" "$old"; then behind=""; fi
    if [ -z "$behind" ] && [ "$(g rev-parse "$old^{tree}")" = "$2" ]; then
      SHA=$old
      printf '  %s is right already\n' "$1"
      return 0
    fi
    parents=(-p "$old")
    message="Take the newest files of the example"
  fi
  if [ -n "$behind" ]; then parents+=(-p "$behind"); fi
  SHA=$(g commit-tree "$2" ${parents[@]+"${parents[@]}"} -m "$message")
  # The ruleset refuses a push to $BASE itself, because no check has run for the new commit.
  if [ "$1" = "$BASE" ]; then rules disabled; fi
  if ! g push -q origin "$SHA:refs/heads/$1"; then
    if [ "$1" = "$BASE" ]; then rules active; fi
    die "the push to $1 failed"
  fi
  printf '  pushed %s to %s\n' "${SHA:0:8}" "$1"
}
run_of() { # COMMIT EVENT: wait until the newest run of the commit has ended, for up to 40 minutes; sets RUN
  local state
  for _ in $(seq 1 240); do
    state=$(gh run list -R "$REPO" --workflow tallylock.yml --event "$2" --commit "$1" --limit 1 \
      --json databaseId,status --jq '.[0] | "\(.databaseId) \(.status)"' 2>/dev/null) || state=""
    if [[ "$state" == *" completed" ]]; then
      RUN=${state% *}
      return 0
    fi
    sleep 10
  done
  die "no run of commit $1 ended within 40 minutes"
}
check_job() { gh run view "$RUN" -R "$REPO" --json jobs --jq '.jobs[] | select(.name == "check") | .conclusion'; }
pull_of() { gh pr list -R "$REPO" --state open --base "$BASE" --head "$1" --json number --jq '.[0].number // empty'; }
text_of() { # BRANCH TEXT: what the branch's pull request says, in TEXT_NOW. An open one gets it now, before its new
  # commit: GitHub runs the check for a new text too, and then that run is for the commit before.
  TEXT_NOW="$2 This pull request is an example and stays open. When a new version of"
  TEXT_NOW="$TEXT_NOW [the check](https://github.com/TriplePassLabs/tallylock-action) comes out, the comment here is"
  TEXT_NOW="$TEXT_NOW made again."
  PR=$(pull_of "$1")
  if [ -z "$PR" ] || [ "$(gh pr view "$PR" -R "$REPO" --json body --jq .body | tr -d '\r')" = "$TEXT_NOW" ]; then
    return 0
  fi
  gh pr edit "$PR" -R "$REPO" --body "$TEXT_NOW" > /dev/null
  printf '  pull request %s has a new text\n' "$PR"
}
pull() { # BRANCH TITLE: the branch's open pull request, opened when there is none; sets PR, RUN, LINK and BODY
  local text mine='[.[] | select(.user.login == "github-actions[bot]"
    and (.body | startswith("<!-- tallylock-action comment: release -->")))]'
  PR=$(pull_of "$1")
  if [ -z "$PR" ]; then
    PR=$(gh pr create -R "$REPO" --base "$BASE" --head "$1" --title "$2" --body "$TEXT_NOW")
    PR=${PR##*/}
  fi
  run_of "$SHA" pull_request
  # The number of our comments, the link to the first one, and its text without the hidden lines: v2.0.0 writes two of
  # them, v2.1.0 three.
  text=$(gh api "repos/$REPO/issues/$PR/comments?per_page=100" \
    --jq "$mine | \"\(length)\n\(.[0].html_url)\n\(.[0].body)\"" | tr -d '\r')
  expect "there is one comment" eq "$(sed -n 1p <<<"$text")" 1
  LINK=$(sed -n 2p <<<"$text")
  BODY=$(sed -e 1,2d -e '/^<!-- tallylock-action /d' <<<"$text")
}
says() { eq "${BODY%%$'\n'*}" "### TallyLock: $1"; }
merge() { # WANTED: what GitHub says about merging $PR, once it has worked it out, for up to a minute
  local state=""
  for _ in $(seq 1 30); do
    state=$(gh pr view "$PR" -R "$REPO" --json mergeStateStatus --jq .mergeStateStatus)
    [ "$state" != "$1" ] || break
    sleep 2
  done
  eq "$state" "$1"
}

if [ ! -d "$WORK/repo/.git" ]; then gh repo clone "$REPO" "$WORK/repo" -- -q; fi
for key in name email; do
  value=$(git -C "$ROOT" config "user.$key") || die "git knows no user.$key in $ROOT"
  g config "user.$key" "$value"
done

printf '== The branch %s\n' "$BASE"
files ''
BASE_TREE=$TREE
branch "$BASE" "$BASE_TREE" "A support assistant, its eval, the lock and the check of every pull request"
rules active
BASE_SHA=$SHA
run_of "$BASE_SHA" push
expect "its run succeeded, so there is a baseline" eq \
  "$(gh run view "$RUN" -R "$REPO" --json conclusion --jq .conclusion)" success

printf '== Trim the prompt\n'
files '/^- Dates: /d'
[ "$TREE" != "$BASE_TREE" ] || die "this change of the prompt changes nothing"
text_of "$BASE-trim-the-prompt" "The prompt gets shorter: the line about dates goes."
branch "$BASE-trim-the-prompt" "$TREE" "Trim the prompt" "$BASE_SHA"
pull "$BASE-trim-the-prompt" "Trim the prompt"
TRIM="https://github.com/$REPO/pull/$PR  (the comment: $LINK)"
expect "the check is red" eq "$(check_job)" failure
expect "the comment says worse" says "worse, so this check is red"
expect "it counts three broken cases" has "$BODY" "Broken cases (3)."
for name in date-launch date-outage date-renewal; do expect "it names $name" has "$BODY" "- \`$name\`"; done
expect "it links to the page that explains it" has "$BODY" "](https://github.com/TriplePassLabs/tallylock-action/blob/v2/COMMENT.md)"
expect "GitHub blocks the merge" merge BLOCKED

printf '== Soften the tone\n'
files 's/^- Be brief and friendly\.$/- Be brief and friendly, never stiff or formal./'
[ "$TREE" != "$BASE_TREE" ] || die "this change of the prompt changes nothing"
text_of "$BASE-soften-the-tone" "The assistant gets a friendlier tone."
branch "$BASE-soften-the-tone" "$TREE" "Soften the tone" "$BASE_SHA"
pull "$BASE-soften-the-tone" "Soften the tone"
SOFTEN="https://github.com/$REPO/pull/$PR  (the comment: $LINK)"
expect "the check is green" eq "$(check_job)" success
expect "the comment says no clear change" says "no clear change, so this check is green"
expect "GitHub allows the merge" merge CLEAN

printf '\nTrim the prompt:  %s\nSoften the tone:  %s\n' "$TRIM" "$SOFTEN"
[ "$FAILS" = 0 ] || die "$FAILS checks failed"
