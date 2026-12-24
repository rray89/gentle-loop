#!/usr/bin/env bash
# Prints the id of a pull request run that already passed on exactly the files
# of the current commit, or nothing. CI then skips repeating that run on main.
#
# A run counts only if this workflow, from a branch of this repository (never a
# fork), finished successfully within the last 7 days. Any doubt or error
# prints nothing, and everything runs.
set -uo pipefail

REPO="${1:?owner/repo}"
TREE="$(git rev-parse 'HEAD^{tree}')" || exit 0
SINCE="$(($(date +%s) - 7 * 86400))"

runs="$(gh api "repos/$REPO/actions/artifacts?name=passed-tree-$TREE&per_page=100" --jq \
  ".artifacts[] | select(.expired | not)
   | select((.created_at | fromdateiso8601) > $SINCE)
   | select(.workflow_run.head_repository_id == .workflow_run.repository_id)
   | .workflow_run.id")" || exit 0

for run in $runs; do
  ok="$(gh api "repos/$REPO/actions/runs/$run" --jq \
    '.event == "pull_request" and .status == "completed" and .conclusion == "success"
     and (.path | startswith(".github/workflows/ci.yml"))')" || exit 0
  if [[ "$ok" == true ]]; then echo "$run"; exit 0; fi
done
