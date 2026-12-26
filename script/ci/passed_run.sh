#!/usr/bin/env bash
# Finds a pull request run that already passed on the same code, so that CI does
# not repeat it.
#
#   passed_run.sh key             prints a hash of the checked-out commit's code
#   passed_run.sh find OWNER/REPO prints the id of a run that passed on that hash,
#                                 or nothing
#
# "Code" is every tracked file except the documents listed below. A new path
# counts as code until it is added here, and no build, test or script may read a
# document.
#
# A run counts only if this workflow, from a branch of this repository (never a
# fork), ran the tests and passed within the last 7 days. Any doubt or error
# prints nothing, and everything runs.
set -uo pipefail

DOCUMENTS='README\.md|AGENTS\.md|CLAUDE\.md|LICENSE|Tests/README\.md|(docs|skills)/.*\.(md|png)'

key() {
  local files
  # Each line is "<mode> <type> <hash><tab><path>".
  files="$(git ls-tree -r --full-tree HEAD)" || return 1
  files="$(grep -vE "^[^"$'\t'"]*"$'\t'"($DOCUMENTS)\$" <<< "$files")" || return 1
  git hash-object --stdin <<< "$files"
}

find_run() {
  local repo="$1" code since runs run ok
  code="$(key)" && [[ -n "$code" ]] || return 0
  since="$(($(date +%s) - 7 * 86400))"
  runs="$(gh api "repos/$repo/actions/artifacts?name=passed-code-$code&per_page=100" --jq \
    ".artifacts[] | select(.expired | not)
     | select((.created_at | fromdateiso8601) > $since)
     | select(.workflow_run.head_repository_id == .workflow_run.repository_id)
     | .workflow_run.id")" || return 0

  for run in $runs; do
    ok="$(gh api "repos/$repo/actions/runs/$run" --jq \
      '.event == "pull_request" and .status == "completed" and .conclusion == "success"
       and (.path | startswith(".github/workflows/ci.yml"))')" || return 0
    if [[ "$ok" == true ]]; then echo "$run"; return 0; fi
  done
}

case "${1:-}" in
  key) key ;;
  find) find_run "${2:?owner/repo}" ;;
  *) echo "usage: $0 key | find OWNER/REPO" >&2; exit 2 ;;
esac
