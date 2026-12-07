#!/usr/bin/env bash
# Adds to the MMW board (the mark-my-work organization's project 2) each issue and pull request,
# open or closed, that is not on it, in every private, unarchived repository of mark-my-work
# with issues enabled: the repositories the board's "Auto-add to project" workflows add from.
# Those workflows add an item only when it is created or changed, so an item created during a
# GitHub outage stays off the board until someone adds it (mark-my-work/mmw#1341).
# It finds those items with GitHub's issue search, so a run reads no item that is on the board:
# a read of every issue ran into HTTP 504 responses (mark-my-work/mmw#1367).
# The board's "Item added to project" workflow gives each added item a Status. Once every item
# is added, the script waits SETTLE_SECONDS for that workflow, then sets Status to Done on each
# closed or merged item it added, as the board's "Item closed" workflow does for an item that
# closes while on the board.
# Usage: add-missing-board-items.sh [--dry-run]   (--dry-run: report what it would add, add nothing)
# Needs GH_TOKEN that reads the issues and pull requests of every repository, and adds items to
# the board and writes their fields: the MMW Automation app's token.
#
# One failed read or write never stops the rest; the script exits 1 at the end if any failed.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/gh-read.sh"

OWNER=mark-my-work
PROJECT_NUMBER=2
STATUS_FIELD=Status
DONE=Done
SETTLE_SECONDS=${SETTLE_SECONDS:-60}   # set only by the tests

failures=()
record_failure() { failures+=("$1"); echo "::error::$1"; }

list_repos() {
  gh_read repo list "$OWNER" --visibility private --no-archived --limit 1000 \
    --json nameWithOwner,hasIssuesEnabled \
    --jq '.[] | select(.hasIssuesEnabled) | .nameWithOwner'
}

# Prints the project's id, the Status field's id and the Done option's id as JSON:
# {"project": <id>, "field": <id>, "done": <id>}.
read_board() {
  local raw
  # shellcheck disable=SC2016  # GraphQL variables
  raw=$(gh_read api graphql -f owner="$OWNER" -F number="$PROJECT_NUMBER" -f field="$STATUS_FIELD" -f query='
      query($owner: String!, $number: Int!, $field: String!) {
        organization(login: $owner) {
          projectV2(number: $number) {
            id
            field(name: $field) { ... on ProjectV2SingleSelectField { id options { id name } } }
          }
        }
      }') || return 1
  jq -c --arg option "$DONE" '.data.organization.projectV2
    | select(.field.id != null)
    | {project: .id, field: .field.id, done: (first(.field.options[] | select(.name == $option) | .id) // null)}
    | select(.done != null)' <<<"$raw"
}

# read_missing <repo> issues|pullRequests: prints one TSV row per item of that kind that is not
# on the board: <content id> <repo>#<number> <state>, where state is OPEN, CLOSED or MERGED.
# The search finds the items; the check of each item's projects repeats it, since the search
# index can trail a change by a few seconds. Without a sort order, a search of more than one
# page returns some items twice.
read_missing() {
  local repo=$1 kind=$2 is raw total read
  case $kind in issues) is="issue" ;; pullRequests) is="pr" ;; esac
  # shellcheck disable=SC2016  # GraphQL variables
  raw=$(gh_read api graphql --paginate -f search="repo:$repo is:$is -project:$OWNER/$PROJECT_NUMBER sort:created-asc" -f query='
      query($search: String!, $endCursor: String) {
        search(type: ISSUE_ADVANCED, query: $search, first: 100, after: $endCursor) {
          issueCount
          pageInfo { hasNextPage endCursor }
          nodes {
            ... on Issue { id number state projectItems(first: 20) { nodes { project { number } } } }
            ... on PullRequest { id number state projectItems(first: 20) { nodes { project { number } } } }
          }
        }
      }') || return 1
  total=$(jq -s '.[0].data.search.issueCount // 0' <<<"$raw")
  read=$(jq -s '[.[].data.search.nodes[]] | length' <<<"$raw")
  [ "$read" -ge "$total" ] || echo "::warning::$repo: read $read of $total $kind; the rest were not checked this run." >&2
  jq -r --arg repo "$repo" --argjson number "$PROJECT_NUMBER" '
    .data.search.nodes[]
    | select(all(.projectItems.nodes[]; .project.number != $number))
    | [.id, "\($repo)#\(.number)", .state] | @tsv' <<<"$raw" | sort -u
}

# Prints the new item's id.
add_item() {
  local project=$1 content=$2
  # shellcheck disable=SC2016  # GraphQL variables
  gh api graphql -f project="$project" -f content="$content" --jq '.data.addProjectV2ItemById.item.id' -f query='
      mutation($project: ID!, $content: ID!) {
        addProjectV2ItemById(input: {projectId: $project, contentId: $content}) { item { id } }
      }'
}

set_done() {
  local project=$1 field=$2 option=$3 item=$4
  # shellcheck disable=SC2016  # GraphQL variables
  gh api graphql -f project="$project" -f item="$item" -f field="$field" -f option="$option" -f query='
      mutation($project: ID!, $item: ID!, $field: ID!, $option: String!) {
        updateProjectV2ItemFieldValue(input: {projectId: $project, itemId: $item, fieldId: $field,
                                              value: {singleSelectOptionId: $option}}) { projectV2Item { id } }
      }' >/dev/null
}

main() {
  local dry_run=false board project field done_option repos repo kind rows content name state item closed=()
  case ${1-} in
    '') ;;
    --dry-run) dry_run=true ;;
    *) echo "usage: add-missing-board-items.sh [--dry-run] -- unknown argument '$1'" >&2; exit 2 ;;
  esac
  [ $# -le 1 ] || { echo "usage: add-missing-board-items.sh [--dry-run]" >&2; exit 2; }

  if ! board=$(read_board) || [ -z "$board" ]; then
    echo "::error::could not read the option '$DONE' of the field '$STATUS_FIELD' of $OWNER's project $PROJECT_NUMBER."
    exit 1
  fi
  project=$(jq -r .project <<<"$board")
  field=$(jq -r .field <<<"$board")
  done_option=$(jq -r .done <<<"$board")
  if ! repos=$(list_repos); then
    echo "::error::could not list $OWNER's repositories."
    exit 1
  fi
  [ "$dry_run" = false ] || echo "Dry run: nothing will be added to the board."

  while read -r repo; do
    [ -n "$repo" ] || continue
    for kind in issues pullRequests; do
      if ! rows=$(read_missing "$repo" "$kind"); then
        record_failure "$repo: could not read its $kind."
        continue
      fi
      while IFS=$'\t' read -r content name state; do
        [ -n "$content" ] || continue
        if [ "$dry_run" = true ]; then
          echo "$name: would add ($state)"
        elif item=$(add_item "$project" "$content") && [ -n "$item" ]; then
          echo "$name: added ($state)"
          [ "$state" = OPEN ] || closed+=("$item"$'\t'"$name")
        else
          record_failure "$name: could not add it to the board."
        fi
      done <<<"$rows"
    done
  done <<<"$repos"

  if [ "${#closed[@]}" -gt 0 ]; then
    # The board's "Item added to project" workflow sets the Status of an added item a few seconds
    # after the add; setting Done before it runs would let it overwrite Done.
    sleep "$SETTLE_SECONDS"
    for row in "${closed[@]}"; do
      IFS=$'\t' read -r item name <<<"$row"
      if set_done "$project" "$field" "$done_option" "$item"; then
        echo "$name: Status set to $DONE"
      else
        record_failure "$name: could not set its Status to $DONE."
      fi
    done
  fi

  if [ "${#failures[@]}" -gt 0 ]; then exit 1; fi
  [ "$dry_run" = true ] || echo "Every issue and pull request is on the board."
}

main "$@"
