#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
. "$(dirname "$0")/lib.sh"
SCRIPT="$ROOT/scripts/set-issue-iteration.sh"
# Before both iterations below start, so no test adds one unless it sets TODAY itself.
export TODAY=2026-05-01

# Two iterations: It1 from 2026-06-01 and It2 from 2026-06-15, 14 days each.
BOARD='{"data":{"organization":{"projectV2":{"id":"PVT_1","field":{"id":"PVTIF_1","configuration":{
  "iterations":[{"id":"it2","title":"Iteration 2","startDate":"2026-06-15","duration":14}],
  "completedIterations":[{"id":"it1","title":"Iteration 1","startDate":"2026-06-01","duration":14}]}}}}}}'

# items_json "<n>|<state>|<stateReason>|<closedAt>|<iteration id>|<labels, comma-separated>" ...
# -> one GraphQL page. An empty part is a blank value; the state "PR" stands for a board item
# that is not an issue.
items_json() {
  local spec nodes=() n s r c i l
  for spec in "$@"; do
    IFS='|' read -r n s r c i l <<<"$spec"
    nodes+=("$(jq -cn --argjson n "$n" --arg s "$s" --arg r "$r" --arg c "$c" --arg i "$i" --arg l "$l" '{id: ("PVTI_\($n)"),
      content: (if $s == "PR" then {} else {number: $n, state: $s,
        stateReason: (if $r == "" then null else $r end), closedAt: (if $c == "" then null else $c end),
        repository: {nameWithOwner: "mark-my-work/mmw"},
        labels: {nodes: ($l | split(",") | map(select(. != "")) | map({name: .}))}} end),
      fieldValueByName: (if $i == "" then null else {iterationId: $i} end)}')")
  done
  printf '{"data":{"organization":{"projectV2":{"items":{"totalCount":%s,"pageInfo":{"hasNextPage":false},"nodes":[%s]}}}}}' "${TOTAL:-${#nodes[@]}}" "$(IFS=,; echo "${nodes[*]}")"
}

common() {
  stub_gh
  reply 'api graphql -f owner=mark-my-work -F number=2 -f field=Iteration -f query=*configuration*' 0 "$BOARD"
  reply 'api graphql -f project=*' 0 '{"data":{}}'
  reply 'api graphql --input -' 0 '{"data":{}}'
}
# The request body of the run's one --input call.
added_body() { cat "$STUB_DIR"/input.*; }

# --- Each completed issue with no Iteration gets the iteration containing its closing date
common
reply 'api graphql --paginate *' 0 "$(items_json \
  '1|CLOSED|COMPLETED|2026-06-01T00:00:00Z|' \
  '2|CLOSED|COMPLETED|2026-06-14T23:59:59Z|' \
  '3|CLOSED|COMPLETED|2026-06-15T00:00:00Z|' \
  '4|CLOSED|COMPLETED|2026-06-20T10:00:00Z|it1' \
  '5|CLOSED|NOT_PLANNED|2026-06-20T10:00:00Z|' \
  '6|OPEN|||' \
  '7|PR|||' \
  '8|CLOSED|COMPLETED|2026-06-03T00:00:00Z||Epic' \
  '9|CLOSED|COMPLETED|2026-06-03T00:00:00Z||epic')"
out=$("$SCRIPT" 2>&1); assert_eq "match: exits 0" "$?" 0
log=$(calls)
assert_contains "match: the first day of an iteration is in it" "$log" "-f project=PVT_1 -f item=PVTI_1 -f field=PVTIF_1 -f iteration=it1"
assert_contains "match: the last moment of an iteration is in it" "$log" "-f item=PVTI_2 -f field=PVTIF_1 -f iteration=it1"
assert_contains "match: the next day is in the next iteration" "$log" "-f item=PVTI_3 -f field=PVTIF_1 -f iteration=it2"
assert_absent  "match: leaves an Iteration already set" "$log" "-f item=PVTI_4 "
assert_absent  "match: skips an issue closed as not planned" "$log" "-f item=PVTI_5 "
assert_absent  "match: skips an open issue" "$log" "-f item=PVTI_6 "
assert_absent  "match: skips an item that is not an issue" "$log" "-f item=PVTI_7 "
assert_absent  "match: skips an epic" "$log" "-f item=PVTI_8 "
assert_absent  "match: skips an epic whose label differs only in case" "$log" "-f item=PVTI_9 "
assert_contains "match: reads only the board items the filter finds" "$log" "-f filter=is:issue is:closed reason:completed no:iteration -label:Epic -f query="
assert_contains "match: passes the filter to the board's items" "$log" "items(first: 100, after: \$endCursor, query: \$filter)"
assert_contains "match: reports each value set by title" "$out" "mark-my-work/mmw#3: Iteration 2"

# --- A dry run reports and writes nothing
common
reply 'api graphql --paginate *' 0 "$(items_json '1|CLOSED|COMPLETED|2026-06-03T09:00:00Z|')"
out=$("$SCRIPT" --dry-run 2>&1); assert_eq "dry run: exits 0" "$?" 0
assert_contains "dry run: says what it would set" "$out" "mark-my-work/mmw#1: would set Iteration 1 (closed 2026-06-03)"
assert_absent  "dry run: writes nothing" "$(calls)" "api graphql -f project="

# --- A closing date in no iteration fails the run, and the others are still set
common
reply 'api graphql --paginate *' 0 "$(items_json '1|CLOSED|COMPLETED|2026-05-31T12:00:00Z|' '2|CLOSED|COMPLETED|2026-06-29T00:00:00Z|' '3|CLOSED|COMPLETED|2026-06-02T00:00:00Z|')"
out=$("$SCRIPT" 2>&1); assert_eq "no iteration: exits 1" "$?" 1
assert_contains "no iteration: names each issue and date" "$out" "no iteration contains the closing date of: mark-my-work/mmw#1 (2026-05-31), mark-my-work/mmw#2 (2026-06-29)"
assert_contains "no iteration: still sets the others" "$(calls)" "-f item=PVTI_3 "

# --- Two pages of items are both read
common
reply 'api graphql --paginate *' 0 "$(TOTAL=2 items_json '1|CLOSED|COMPLETED|2026-06-02T00:00:00Z|')$(TOTAL=2 items_json '8|CLOSED|COMPLETED|2026-06-16T00:00:00Z|')"
out=$("$SCRIPT" 2>&1); assert_eq "pages: exits 0" "$?" 0
assert_contains "pages: sets the second page" "$(calls)" "-f item=PVTI_8 -f field=PVTIF_1 -f iteration=it2"
assert_absent  "pages: no short-read warning" "$out" "board items; the rest"

# --- Fewer items read than exist is warned
common
reply 'api graphql --paginate *' 0 "$(TOTAL=5 items_json '1|CLOSED|COMPLETED|2026-06-02T00:00:00Z|')"
out=$("$SCRIPT" 2>&1)
assert_contains "short read: warns" "$out" "read 1 of 5 board items"

# --- A failed write is a failure, and the rest are still written
common
reply 'api graphql --paginate *' 0 "$(items_json '1|CLOSED|COMPLETED|2026-06-02T00:00:00Z|' '2|CLOSED|COMPLETED|2026-06-03T00:00:00Z|')"
reply_first 'api graphql -f project=PVT_1 -f item=PVTI_1 *' 1 '{"message":"Resource not accessible by integration"}'
out=$("$SCRIPT" 2>&1); assert_eq "failed write: exits 1" "$?" 1
assert_contains "failed write: names the issue" "$out" "mark-my-work/mmw#1: failed to set Iteration 1"
assert_contains "failed write: still writes the next" "$(calls)" "-f item=PVTI_2 "

# --- A board with no Iteration field is a failure that reads no items
stub_gh
reply 'api graphql -f owner=mark-my-work -F number=2 -f field=Iteration -f query=*configuration*' 0 '{"data":{"organization":{"projectV2":{"id":"PVT_1","field":null}}}}'
out=$("$SCRIPT" 2>&1); assert_eq "no field: exits 1" "$?" 1
assert_contains "no field: says so" "$out" "could not read the field 'Iteration'"
assert_absent  "no field: reads no items" "$(calls)" "--paginate"

# --- An unreadable item list is a failure
common
reply 'api graphql --paginate *' 1 '{"message":"boom"}'
out=$("$SCRIPT" 2>&1); assert_eq "item read: exits 1" "$?" 1
assert_contains "item read: says so" "$out" "could not read the items"

# --- An unknown argument is a usage error, not a run that does nothing
stub_gh
out=$("$SCRIPT" --dryrun 2>&1); assert_eq "unknown argument: exits 2" "$?" 2
assert_contains "unknown argument: names it" "$out" "unknown argument '--dryrun'"
assert_absent "unknown argument: reads nothing" "$(calls)" "api graphql"

# --- With one iteration ahead, the next is added, titled with its end date, keeping every id
common
reply 'api graphql --paginate *' 0 "$(items_json)"
out=$(TODAY=2026-06-10 "$SCRIPT" 2>&1); assert_eq "add one: exits 0" "$?" 0
body=$(added_body)
assert_contains "add one: reports it" "$out" "added iteration 2026-07-12 (2026-06-29, 14 days)"
assert_eq "add one: keeps the existing iterations with their ids, then adds the new one" \
  "$(jq -c '.variables.input.iterationConfiguration.iterations' <<<"$body")" \
  '[{"id":"it1","title":"Iteration 1","startDate":"2026-06-01","duration":14},{"id":"it2","title":"Iteration 2","startDate":"2026-06-15","duration":14},{"title":"2026-07-12","startDate":"2026-06-29","duration":14}]'
assert_eq "add one: on the Iteration field" "$(jq -r '.variables.input.fieldId' <<<"$body")" PVTIF_1

# --- With the list run out, iterations are added until two start after today
common
reply 'api graphql --paginate *' 0 "$(items_json)"
TODAY=2026-07-15 "$SCRIPT" >/dev/null 2>&1
assert_eq "catch up: adds until two start after today" \
  "$(jq -c '[.variables.input.iterationConfiguration.iterations[2:][] | .startDate]' <<<"$(added_body)")" \
  '["2026-06-29","2026-07-13","2026-07-27","2026-08-10"]'

# --- With two iterations ahead, none is added
common
reply 'api graphql --paginate *' 0 "$(items_json)"
"$SCRIPT" >/dev/null 2>&1
assert_absent "enough ahead: adds none" "$(calls)" "--input -"

# --- A dry run reports the iteration it would add, and adds none
common
reply 'api graphql --paginate *' 0 "$(items_json)"
out=$(TODAY=2026-06-10 "$SCRIPT" --dry-run 2>&1)
assert_contains "dry add: says what it would add" "$out" "would add iteration 2026-07-12 (2026-06-29, 14 days)"
assert_absent  "dry add: adds none" "$(calls)" "--input -"

# --- A failed add is a failure, and the issues are still set
common
reply_first 'api graphql --input -' 1 '{"message":"Resource not accessible by integration"}'
reply 'api graphql --paginate *' 0 "$(items_json '1|CLOSED|COMPLETED|2026-06-02T00:00:00Z|')"
out=$(TODAY=2026-06-10 "$SCRIPT" 2>&1); assert_eq "failed add: exits 1" "$?" 1
assert_contains "failed add: names the iteration" "$out" "could not add the next iteration(s): 2026-07-12"
assert_contains "failed add: still sets the issues" "$(calls)" "-f item=PVTI_1 "

# --- The workflow runs the script, with --dry-run when that input is ticked
wf="$ROOT/.github/workflows/reconcile-issue-labels.yml"
assert_contains "workflow: runs the script" "$(cat "$wf")" "scripts/set-issue-iteration.sh"
# shellcheck disable=SC2016  # the workflow's own text, not an expansion
assert_contains "workflow: passes --dry-run" "$(cat "$wf")" 'if [ "$ITERATION_DRY_RUN" = true ]; then args+=(--dry-run); fi'

# --- A read GitHub ends with HTTP 504 fails the run, with what identifies the request
common
reply 'api graphql --paginate *' 1 '' "$GATEWAY_TIMEOUT"
out=$("$SCRIPT" 2>&1); assert_eq "504: exits 1" "$?" 1
assert_contains "504: reports the failed request" "$out" "::warning::GitHub API read failed: POST /graphql, page 1; started 2026-12-07 00:26:27.1 +0000; took 10.2s; HTTP 504; X-GitHub-Request-Id AB12:CD34;"
assert_eq "504: reads once, never again" "$(calls | grep -c 'api graphql --paginate')" 1

finish
