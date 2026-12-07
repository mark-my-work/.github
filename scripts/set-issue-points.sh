#!/usr/bin/env bash
# Sets the Points field on every issue, open or closed, in every private repository of
# mark-my-work, that has no Points, has both Human Effort and Implementation Risk, and is not
# an epic (has no EPIC_LABEL): Points = Human Effort's weight x Implementation Risk's weight.
# It finds those issues with GitHub's issue search, so a run reads no other issue: a read of
# every issue, with every field value, ran into HTTP 504 responses (mark-my-work/mmw#1367).
#   Human Effort:        Low 1, Medium 2, High 3
#   Implementation Risk: Low 1, Medium 2, High 4
# A Points value already set is never changed, so a value set by hand stays.
# mark-my-work/mmw#800 chose the weights; its estimate-lookup-table.md states why.
# Usage: set-issue-points.sh [--dry-run]   (--dry-run: report what it would set, set nothing)
# Needs GH_TOKEN that reads and writes the organization's issue fields on every repository:
# the MMW Automation app's token.
#
# One failure never stops the rest: each repository and each write is isolated, every
# failed read or write is recorded, and the script exits 1 at the end if any happened.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/gh-read.sh"

OWNER=mark-my-work
POINTS_FIELD=Points
EFFORT_FIELD='Human Effort'
RISK_FIELD='Implementation Risk'
EPIC_LABEL=Epic
declare -A EFFORT_WEIGHT=([Low]=1 [Medium]=2 [High]=3)
declare -A RISK_WEIGHT=([Low]=1 [Medium]=2 [High]=4)

failures=()
record_failure() { failures+=("$1"); echo "::error::$1"; }

list_repos() {
  gh_read repo list "$OWNER" --visibility private --no-archived --limit 1000 \
    --json nameWithOwner,hasIssuesEnabled \
    --jq '.[] | select(.hasIssuesEnabled) | .nameWithOwner'
}

# Prints the id of the repository's number field named POINTS_FIELD. Returns 1 when the
# repository cannot see it, 2 when the read failed.
points_field_id() {
  local repo=$1 fields id
  # shellcheck disable=SC2016  # GraphQL variables
  fields=$(gh_read api graphql -f owner="${repo%/*}" -f repo="${repo#*/}" -f query='
      query($owner: String!, $repo: String!) {
        repository(owner: $owner, name: $repo) { issueFields(first: 100) { nodes { ... on IssueFieldNumber { id name } } } }
      }') || return 2
  id=$(jq -r --arg f "$POINTS_FIELD" 'first(.data.repository.issueFields.nodes[]? | select(.name == $f) | .id) // empty' <<<"$fields")
  [ -n "$id" ] || return 1
  printf '%s\n' "$id"
}

# search_field <field name>: the name the issue search uses for the field, as in
# field.human-effort: lower-case, with each space a hyphen.
search_field() { local name=${1,,}; printf 'field.%s' "${name// /-}"; }

# Prints one TSV row per issue the search finds: <number> <node id> <Human Effort> <Implementation Risk> <has Points>.
# An empty column is a blank field. The caller checks the fields again: the search index can
# trail a change to an issue's fields by a few seconds.
read_issues() {
  local repo=$1 search raw total read truncated
  # Without a sort order, a search of more than one page returns some issues twice.
  search="repo:$repo is:issue no:$(search_field "$POINTS_FIELD") -label:$EPIC_LABEL has:$(search_field "$EFFORT_FIELD") has:$(search_field "$RISK_FIELD") sort:created-asc"
  # shellcheck disable=SC2016  # $search and $endCursor are GraphQL variables
  raw=$(gh_read api graphql --paginate -f search="$search" -f query='
      query($search: String!, $endCursor: String) {
        search(type: ISSUE_ADVANCED, query: $search, first: 100, after: $endCursor) {
          issueCount
          pageInfo { hasNextPage endCursor }
          nodes {
            ... on Issue {
              number
              id
              issueFieldValues(first: 100) {
                totalCount
                nodes {
                  ... on IssueFieldSingleSelectValue { name field { ... on IssueFieldSingleSelect { name } } }
                  ... on IssueFieldNumberValue { value field { ... on IssueFieldNumber { name } } }
                }
              }
            }
          }
        }
      }') || return 1
  total=$(jq -s '.[0].data.search.issueCount // 0' <<<"$raw")
  read=$(jq -s '[.[].data.search.nodes[]] | length' <<<"$raw")
  [ "$read" -ge "$total" ] || echo "::warning::$repo: read $read of $total issues; the rest were not checked this run." >&2
  truncated=$(jq -r '.data.search.nodes[] | select(.issueFieldValues.totalCount > 100) | .number' <<<"$raw" | paste -sd, -)
  [ -z "$truncated" ] || echo "::warning::$repo: issue(s) #$truncated have over 100 field values; their fields may be misread." >&2
  EFFORT=$EFFORT_FIELD RISK=$RISK_FIELD POINTS=$POINTS_FIELD jq -r '.data.search.nodes[]
    | (.issueFieldValues.nodes | map(select(.field.name != null))) as $v
    | [ .number, .id,
        (first($v[] | select(.field.name == env.EFFORT) | .name) // ""),
        (first($v[] | select(.field.name == env.RISK) | .name) // ""),
        any($v[]; .field.name == env.POINTS) ] | @tsv' <<<"$raw"
}

set_points() {
  local repo=$1 number=$2 issue_id=$3 field_id=$4 points=$5
  # shellcheck disable=SC2016  # GraphQL variables
  if gh api graphql -f issue="$issue_id" -f field="$field_id" -F points="$points" -f query='
      mutation($issue: ID!, $field: ID!, $points: Float!) {
        setIssueFieldValue(input: {issueId: $issue, issueFields: [{fieldId: $field, numberValue: $points}]}) { clientMutationId }
      }' >/dev/null; then
    echo "$repo#$number: Points $points"
    return 0
  fi
  echo "::warning::$repo#$number: failed to set Points $points"
  return 1
}

reconcile_repo() {
  local repo=$1 dry_run=$2 field_id rows failed=0 number issue_id effort risk has_points points
  field_id=$(points_field_id "$repo"); case $? in
    0) ;;
    1) record_failure "$repo: no issue field named '$POINTS_FIELD' is visible; no Points set there."; return ;;
    *) record_failure "$repo: could not read the issue field definitions; no Points set there."; return ;;
  esac
  if ! rows=$(read_issues "$repo"); then
    record_failure "$repo: could not read the issues and their field values"
    return
  fi
  while IFS=$'\t' read -r number issue_id effort risk has_points; do
    [ -n "$number" ] || continue
    if [ "$has_points" != false ] || [ -z "$effort" ] || [ -z "$risk" ]; then continue; fi
    if [ -z "${EFFORT_WEIGHT[$effort]+set}" ] || [ -z "${RISK_WEIGHT[$risk]+set}" ]; then
      echo "::warning::$repo#$number: no weight for Human Effort '$effort' or Implementation Risk '$risk'; Points not set."
      failed=1
      continue
    fi
    points=$((EFFORT_WEIGHT[$effort] * RISK_WEIGHT[$risk]))
    if [ "$dry_run" = true ]; then
      echo "$repo#$number: would set Points $points ($effort x $risk)"
    else
      set_points "$repo" "$number" "$issue_id" "$field_id" "$points" || failed=1
    fi
  done <<<"$rows"
  [ "$failed" -eq 0 ] || record_failure "$repo: Points"
}

main() {
  local dry_run=false repos repo
  case ${1-} in
    '') ;;
    --dry-run) dry_run=true ;;
    *) echo "usage: set-issue-points.sh [--dry-run] -- unknown argument '$1'" >&2; exit 2 ;;
  esac
  [ $# -le 1 ] || { echo "usage: set-issue-points.sh [--dry-run]" >&2; exit 2; }

  if ! repos=$(list_repos) || [ -z "$repos" ]; then
    echo "::error::could not list $OWNER's repositories, or found none."
    exit 1
  fi
  echo "Repositories: $(paste -sd' ' <<<"$repos")"
  [ "$dry_run" = false ] || echo "Dry run: no Points will be set."

  while read -r repo; do
    reconcile_repo "$repo" "$dry_run"
  done <<<"$repos"

  if [ "${#failures[@]}" -gt 0 ]; then
    echo "::error::${#failures[@]} Points failure(s): $(printf '%s; ' "${failures[@]}")"
    exit 1
  fi
  echo "Points set wherever they were due."
}

main "$@"
