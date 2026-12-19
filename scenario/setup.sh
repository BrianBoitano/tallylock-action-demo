#!/usr/bin/env bash
# One-time settings of the demo repository, the "Repository settings that make the gate hold" of spec 7.1.
# Every call is idempotent: run it again to check or repair the settings.
#
# Needs: gh, and GH_TOKEN in the environment for an account with admin rights on the repository.
# Usage: REPO=TriplePassLabs/tallylock-action-demo bash scenario/setup.sh
set -euo pipefail
REPO=${REPO:-TriplePassLabs/tallylock-action-demo}
: "${GH_TOKEN:?Set GH_TOKEN in the environment. This script never prints it.}"
export GH_PROMPT_DISABLED=1

say() { printf '%s\n' "$*"; }

# 1. Immutable releases on (PUT /repos/{owner}/{repo}/immutable-releases). A published release can then no
#    longer change its assets or move its tag, so a baseline receipt cannot be replaced.
say "1. Turning on immutable releases"
gh api -X PUT "repos/$REPO/immutable-releases" --silent
gh api "repos/$REPO/immutable-releases" || say "   (the setting cannot be read back with this token)"

# 2. Default GITHUB_TOKEN permissions read-only: every job states its own permissions.
say "2. Default workflow token: read-only"
gh api -X PUT "repos/$REPO/actions/permissions/workflow" -f default_workflow_permissions=read \
  -F can_approve_pull_request_reviews=false --silent

# 3. Rulesets. ruleset NAME TARGET JSON creates the ruleset when no ruleset has that name.
ruleset() {
  local name=$1 body=$2 id
  id=$(gh api "repos/$REPO/rulesets" --jq ".[] | select(.name == \"$name\") | .id")
  if [ -n "$id" ]; then
    say "   ruleset '$name' exists (id $id); updating it"
    printf '%s' "$body" | gh api -X PUT "repos/$REPO/rulesets/$id" --input - --silent
  else
    printf '%s' "$body" | gh api -X POST "repos/$REPO/rulesets" --input - --silent
    say "   ruleset '$name' created"
  fi
}

# 3a. Release tags v* and beta/v*: restrict updates and deletions, block force pushes. A tag cannot be moved
#     to a commit that was not checked.
say "3a. Tag ruleset on v* and beta/v*"
ruleset "tallylock release tags" '{
  "name": "tallylock release tags", "target": "tag", "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/tags/v*", "refs/tags/beta/v*"], "exclude": []}},
  "rules": [{"type": "update"}, {"type": "deletion"}, {"type": "non_fast_forward"}]
}'

# 3b. The ledger store branches (tallylock-ledger, and tallylock-ledger-sN for a scenario series): block force
#     pushes, restrict deletions. S-2 catches rewrites by new commits.
say "3b. Branch ruleset on tallylock-ledger and tallylock-ledger-s*"
ruleset "tallylock ledger store" '{
  "name": "tallylock ledger store", "target": "branch", "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/heads/tallylock-ledger", "refs/heads/tallylock-ledger-s*"], "exclude": []}},
  "rules": [{"type": "deletion"}, {"type": "non_fast_forward"}]
}'

# 4. Environment "release", deployable only from tags v* and beta/v*: release and publishing secrets would live
#    only in the release job, after the check passed.
say "4. Environment release with deployment tag rules"
printf '%s' '{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}' |
  gh api -X PUT "repos/$REPO/environments/release" --input - --silent
existing=$(gh api "repos/$REPO/environments/release/deployment-branch-policies" --jq '.branch_policies[].name')
for pattern in 'v*' 'beta/v*'; do
  if ! grep -qxF "$pattern" <<<"$existing"; then
    gh api -X POST "repos/$REPO/environments/release/deployment-branch-policies" -f name="$pattern" -f type=tag \
      --silent
    say "   tag rule $pattern added"
  fi
done

# 5. The repository variable T-14 switches between warn and block.
say "5. Variable TALLYLOCK_ON_EARLIER_BLOCKED=warn"
gh variable set TALLYLOCK_ON_EARLIER_BLOCKED --body warn -R "$REPO"

say "Done. Check the settings page: Settings > General > Releases shows immutable releases on."
