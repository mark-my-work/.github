#!/usr/bin/env bash
# Sets the Iteration field on the MMW board (the mark-my-work organization's project 2) for
# every issue on the board that was closed as completed and has no Iteration: the iteration
# whose dates contain the issue's closing date, in UTC. An epic (an issue with EPIC_LABEL) gets
# no Iteration. An Iteration already set is never changed, so a value set by hand stays.
# It finds those issues with the board's own filter, so a run reads no other board item: a read
# of every item ran into HTTP 504 responses (mark-my-work/mmw#1367). The board's Insights sum Points by Iteration to show
# velocity (mark-my-work/mmw#800).
# First, while fewer than MIN_AHEAD iterations start after today (UTC), it adds the next
# iteration: as long as the last one, starting the day after it ends, and titled with its own
# end date, YYYY-MM-DD, the board's naming convention.
# Usage: set-issue-iteration.sh [--dry-run]   (--dry-run: report what it would set, set nothing)
# Needs GH_TOKEN that reads the board and the issues on it, and writes the board's fields and
# their settings:
# the MMW Automation app's token.
#
# A completed issue whose closing date is in no iteration is a failure: add the missing
# iteration in the board's settings. One failed write never stops the rest; the script exits 1
# at the end if any write failed or any closing date was in no iteration.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/gh-read.sh"

OWNER=mark-my-work
PROJECT_NUMBER=2
ITERATION_FIELD=Iteration
EPIC_LABEL=Epic
MIN_AHEAD=2
TODAY=${TODAY:-$(date -u +%F)}   # TODAY is set only by the tests

failures=()
record_failure() { failures+=("$1"); echo "::error::$1"; }

# Prints the project's id, the Iteration field's id, and the field's iterations as JSON:
# {"project": <id>, "field": <id>, "iterations": [{id, title, startDate, duration}, ...]}.
read_board() {
  local raw
  # shellcheck disable=SC2016  # GraphQL variables
  raw=$(gh_read api graphql -f owner="$OWNER" -F number="$PROJECT_NUMBER" -f field="$ITERATION_FIELD" -f query='
      query($owner: String!, $number: Int!, $field: String!) {
        organization(login: $owner) {
          projectV2(number: $number) {
            id
            field(name: $field) {
              ... on ProjectV2IterationField {
                id
                configuration {
                  iterations { id title startDate duration }
                  completedIterations { id title startDate duration }
                }
              }
            }
          }
        }
      }') || return 1
  jq -c '.data.organization.projectV2
    | select(.field.id != null)
    | {project: .id, field: .field.id,
       iterations: (.field.configuration.iterations + .field.configuration.completedIterations)}' <<<"$raw"
}

# Prints the iterations to add, as JSON lines {title, startDate, duration}, so that MIN_AHEAD
# iterations start after TODAY. Prints nothing when the field has no iteration to follow.
next_iterations() {
  local board=$1
  jq -c --arg today "$TODAY" --argjson min "$MIN_AHEAD" '
    def day: . + "T00:00:00Z" | fromdateiso8601;
    def date: strftime("%Y-%m-%d");
    (.iterations | sort_by(.startDate)) as $its
    | if ($its | length) == 0 then empty else
        ([$its[] | select((.startDate | day) > ($today | day))] | length) as $ahead
        | ($its[-1]) as $last
        | ($min - $ahead) as $need
        | if $need <= 0 then empty else
            [range(1; 10000) | ($last.startDate | day) + $last.duration * 86400 * .] as $starts
            | ([$starts | to_entries[] | select(.value > ($today | day)) | .key][$need - 1] + 1) as $count
            | $starts[0:$count][]
            | {title: ((. + ($last.duration - 1) * 86400) | date),
               startDate: date, duration: $last.duration}
          end
      end' <<<"$board"
}

# Replaces the field's iterations with the existing ones, each with its id so that it keeps the
# issues set to it, plus the new ones on stdin.
add_iterations() {
  local board=$1 new=$2 body
  body=$(jq -c --argjson new "$(jq -s . <<<"$new")" '
    (.iterations | sort_by(.startDate)) as $its
    | {query: "mutation($input: UpdateProjectV2FieldInput!) { updateProjectV2Field(input: $input) { projectV2Field { ... on ProjectV2IterationField { id } } } }",
       variables: {input: {fieldId: .field, iterationConfiguration: {
         startDate: $its[0].startDate, duration: $its[-1].duration,
         iterations: ([$its[] | {id, title, startDate, duration}] + $new)}}}}' <<<"$board")
  gh api graphql --input - <<<"$body" >/dev/null
}

# Prints one TSV row per completed issue on the board that has no Iteration and is not an epic:
# <item id> <repository>#<number> <closing date> <iteration id> <iteration title>; both iteration
# columns are empty when no iteration contains the closing date. The board's filter finds the
# items; the checks below repeat it, so that an item the filter returns in error is never set.
read_items() {
  local board=$1 raw total read
  # shellcheck disable=SC2016  # GraphQL variables
  raw=$(gh_read api graphql --paginate -f owner="$OWNER" -F number="$PROJECT_NUMBER" -f field="$ITERATION_FIELD" \
      -f filter="is:issue is:closed reason:completed no:${ITERATION_FIELD,,} -label:$EPIC_LABEL" -f query='
      query($owner: String!, $number: Int!, $field: String!, $filter: String!, $endCursor: String) {
        organization(login: $owner) {
          projectV2(number: $number) {
            items(first: 100, after: $endCursor, query: $filter) {
              totalCount
              pageInfo { hasNextPage endCursor }
              nodes {
                id
                content { ... on Issue { number state stateReason closedAt repository { nameWithOwner } labels(first: 100) { nodes { name } } } }
                fieldValueByName(name: $field) { ... on ProjectV2ItemFieldIterationValue { iterationId } }
              }
            }
          }
        }
      }') || return 1
  total=$(jq -s '.[0].data.organization.projectV2.items.totalCount // 0' <<<"$raw")
  read=$(jq -s '[.[].data.organization.projectV2.items.nodes[]] | length' <<<"$raw")
  [ "$read" -ge "$total" ] || echo "::warning::read $read of $total board items; the rest were not checked this run." >&2
  EPIC=$EPIC_LABEL jq -r --argjson board "$board" '
    def day: .[0:10] + "T00:00:00Z" | fromdateiso8601;
    .data.organization.projectV2.items.nodes[]
    | select(.content.state == "CLOSED" and .content.stateReason == "COMPLETED")
    | select(.fieldValueByName.iterationId == null)
    | select(all(.content.labels.nodes[]?; (.name | ascii_downcase) != (env.EPIC | ascii_downcase)))
    | (.content.closedAt | day) as $closed
    | [ .id,
        "\(.content.repository.nameWithOwner)#\(.content.number)",
        .content.closedAt[0:10],
        (first($board.iterations[]
          | select((.startDate | day) <= $closed and $closed < (.startDate | day) + .duration * 86400)) // {}
          | .id // "", .title // "") ] | @tsv' <<<"$raw"
}

set_iteration() {
  local project=$1 field=$2 item=$3 iteration=$4 issue=$5 title=$6
  # shellcheck disable=SC2016  # GraphQL variables
  if gh api graphql -f project="$project" -f item="$item" -f field="$field" -f iteration="$iteration" -f query='
      mutation($project: ID!, $item: ID!, $field: ID!, $iteration: String!) {
        updateProjectV2ItemFieldValue(input: {projectId: $project, itemId: $item, fieldId: $field,
                                              value: {iterationId: $iteration}}) { projectV2Item { id } }
      }' >/dev/null; then
    echo "$issue: $title"
    return 0
  fi
  echo "::warning::$issue: failed to set $title"
  return 1
}

main() {
  local dry_run=false board new project field rows item issue closed iteration title failed=0 unplaced=()
  case ${1-} in
    '') ;;
    --dry-run) dry_run=true ;;
    *) echo "usage: set-issue-iteration.sh [--dry-run] -- unknown argument '$1'" >&2; exit 2 ;;
  esac
  [ $# -le 1 ] || { echo "usage: set-issue-iteration.sh [--dry-run]" >&2; exit 2; }

  if ! board=$(read_board) || [ -z "$board" ]; then
    echo "::error::could not read the field '$ITERATION_FIELD' of $OWNER's project $PROJECT_NUMBER."
    exit 1
  fi
  new=$(next_iterations "$board")
  if [ -n "$new" ]; then
    if [ "$dry_run" = true ]; then
      jq -r '"would add iteration \(.title) (\(.startDate), \(.duration) days)"' <<<"$new"
    elif add_iterations "$board" "$new"; then
      jq -r '"added iteration \(.title) (\(.startDate), \(.duration) days)"' <<<"$new"
      board=$(read_board) || { echo "::error::could not read the field '$ITERATION_FIELD' again after adding iterations."; exit 1; }
    else
      record_failure "could not add the next iteration(s): $(jq -r .title <<<"$new" | paste -sd' ' -)"
    fi
  fi
  project=$(jq -r .project <<<"$board")
  field=$(jq -r .field <<<"$board")
  if ! rows=$(read_items "$board"); then
    echo "::error::could not read the items of $OWNER's project $PROJECT_NUMBER."
    exit 1
  fi
  [ "$dry_run" = false ] || echo "Dry run: no Iteration will be set."

  while IFS=$'\t' read -r item issue closed iteration title; do
    [ -n "$item" ] || continue
    if [ -z "$iteration" ]; then
      unplaced+=("$issue ($closed)")
    elif [ "$dry_run" = true ]; then
      echo "$issue: would set $title (closed $closed)"
    else
      set_iteration "$project" "$field" "$item" "$iteration" "$issue" "$title" || failed=1
    fi
  done <<<"$rows"

  [ "$failed" -eq 0 ] || record_failure "one or more Iteration writes failed; see the warnings above."
  [ "${#unplaced[@]}" -eq 0 ] || record_failure "no iteration contains the closing date of: $(printf '%s, ' "${unplaced[@]}" | sed 's/, $//'). Add the iteration in the board's settings."
  if [ "${#failures[@]}" -gt 0 ]; then exit 1; fi
  echo "Iteration set wherever it was due."
}

main "$@"
