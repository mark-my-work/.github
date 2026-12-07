#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
. "$(dirname "$0")/lib.sh"
SCRIPT="$ROOT/scripts/add-missing-board-items.sh"
export SETTLE_SECONDS=0

BOARD='{"data":{"organization":{"projectV2":{"id":"PVT_1","field":{"id":"PVTSSF_1","options":[
  {"id":"opt_backlog","name":"Backlog"},{"id":"opt_done","name":"Done"}]}}}}}'
REPOS='[{"nameWithOwner":"mark-my-work/mmw","hasIssuesEnabled":true},
  {"nameWithOwner":"mark-my-work/mmw-hr","hasIssuesEnabled":true},
  {"nameWithOwner":"mark-my-work/.github-template","hasIssuesEnabled":false}]'

# page <kind> "<n>|<state>|<project numbers, comma-separated>" ... -> one page of search results.
# The kind, issues or pullRequests, names the items for the reader: both have the same shape.
page() {
  local spec nodes=() n s p; shift
  for spec in "$@"; do
    IFS='|' read -r n s p <<<"$spec"
    nodes+=("$(jq -cn --argjson n "$n" --arg s "$s" --arg p "$p" '{id: ("C_\($n)"), number: $n, state: $s,
      projectItems: {nodes: [($p | split(",")[] | select(. != "") | {project: {number: tonumber}})]}}')")
  done
  printf '{"data":{"search":{"issueCount":%s,"pageInfo":{"hasNextPage":false},"nodes":[%s]}}}' \
    "${TOTAL:-${#nodes[@]}}" "$(IFS=,; echo "${nodes[*]}")"
}

# common: the board, the repositories, an empty page for every read no test sets, and
# successful writes. A test's own reads go first, with reply_first.
common() {
  stub_gh
  reply 'api graphql -f owner=mark-my-work -F number=2 -f field=Status -f query=*' 0 "$BOARD"
  reply 'repo list mark-my-work --visibility private --no-archived *' 0 "$REPOS"
  reply 'api graphql --paginate -f search=* is:issue *' 0 "$(page issues)"
  reply 'api graphql --paginate -f search=* is:pr *' 0 "$(page pullRequests)"
  reply 'api graphql -f project=PVT_1 -f content=*' 0 '{"data":{"addProjectV2ItemById":{"item":{"id":"PVTI_new"}}}}'
  reply 'api graphql -f project=PVT_1 -f item=*' 0 '{"data":{}}'
}
issues_of() { reply_first "api graphql --paginate -f search=repo:mark-my-work/$1 is:issue *" 0 "$2"; }
prs_of() { reply_first "api graphql --paginate -f search=repo:mark-my-work/$1 is:pr *" 0 "$2"; }

# --- Each issue and pull request not on the board is added; closed and merged ones get Done
common
issues_of mmw "$(page issues '1|OPEN|' '2|CLOSED|' '3|OPEN|2' '4|OPEN|5')"
prs_of mmw "$(page pullRequests '10|MERGED|' '11|CLOSED|2')"
issues_of mmw-hr "$(page issues '20|OPEN|')"
out=$("$SCRIPT" 2>&1); assert_eq "add: exits 0" "$?" 0
log=$(calls)
assert_contains "add: an open issue" "$log" "-f project=PVT_1 -f content=C_1 "
assert_contains "add: a closed issue" "$log" "-f project=PVT_1 -f content=C_2 "
assert_absent  "add: skips an issue the search returns that is on the board" "$log" "-f content=C_3 "
assert_contains "add: an issue on another project only" "$log" "-f project=PVT_1 -f content=C_4 "
assert_contains "add: a merged pull request" "$log" "-f project=PVT_1 -f content=C_10 "
assert_absent  "add: skips a pull request the search returns that is on the board" "$log" "-f content=C_11 "
assert_contains "add: searches for issues not on the board" "$log" "api graphql --paginate -f search=repo:mark-my-work/mmw is:issue -project:mark-my-work/2 sort:created-asc -f query="
assert_contains "add: searches for pull requests not on the board" "$log" "api graphql --paginate -f search=repo:mark-my-work/mmw is:pr -project:mark-my-work/2 sort:created-asc -f query="
assert_absent  "add: reads no repository's whole list" "$log" "issues(first:"
assert_contains "add: every repository with issues" "$log" "-f project=PVT_1 -f content=C_20 "
assert_absent  "add: skips a repository without issues" "$log" "name=.github-template"
assert_eq "add: Done on the closed issue and the merged pull request only" \
  "$(grep -c -- '-f item=PVTI_new -f field=PVTSSF_1 -f option=opt_done' <<<"$log")" 2
assert_eq "add: Done is set only after every item is added" \
  "$(grep -n -e '-f content=' -e '-f option=' <<<"$log" | tail -n 3 | grep -c -- '-f option=')" 2
assert_contains "add: reports each item" "$out" "mark-my-work/mmw#10: added (MERGED)"
assert_contains "add: reports each Done" "$out" "mark-my-work/mmw#2: Status set to Done"

# --- A dry run reports and writes nothing
common
issues_of mmw "$(page issues '1|OPEN|' '2|CLOSED|')"
out=$("$SCRIPT" --dry-run 2>&1); assert_eq "dry run: exits 0" "$?" 0
assert_contains "dry run: says what it would add" "$out" "mark-my-work/mmw#2: would add (CLOSED)"
assert_absent  "dry run: writes nothing" "$(calls)" "-f project=PVT_1"

# --- A failed add is a failure, and the rest are still added
common
issues_of mmw "$(page issues '1|CLOSED|' '2|OPEN|')"
reply_first 'api graphql -f project=PVT_1 -f content=C_1 *' 1 '{"message":"Resource not accessible by integration"}'
out=$("$SCRIPT" 2>&1); assert_eq "failed add: exits 1" "$?" 1
assert_contains "failed add: names the item" "$out" "mark-my-work/mmw#1: could not add it to the board."
assert_contains "failed add: still adds the next" "$(calls)" "-f content=C_2 "
assert_absent  "failed add: sets no Status on the item it could not add" "$(calls)" "-f option="

# --- A failed Status write is a failure
common
issues_of mmw "$(page issues '1|CLOSED|')"
reply_first 'api graphql -f project=PVT_1 -f item=*' 1 '{"message":"boom"}'
out=$("$SCRIPT" 2>&1); assert_eq "failed Done: exits 1" "$?" 1
assert_contains "failed Done: names the item" "$out" "mark-my-work/mmw#1: could not set its Status to Done."

# --- An unreadable repository is a failure, and the other repositories are still read
common
reply_first 'api graphql --paginate -f search=repo:mark-my-work/mmw is:issue *' 1 '{"message":"boom"}'
issues_of mmw-hr "$(page issues '20|OPEN|')"
out=$("$SCRIPT" 2>&1); assert_eq "read: exits 1" "$?" 1
assert_contains "read: names the repository" "$out" "mark-my-work/mmw: could not read its issues."
assert_contains "read: still adds from the next repository" "$(calls)" "-f content=C_20 "

# --- Fewer items read than exist is warned
common
issues_of mmw "$(TOTAL=5 page issues '1|OPEN|2')"
out=$("$SCRIPT" 2>&1)
assert_contains "short read: warns" "$out" "mark-my-work/mmw: read 1 of 5 issues"

# --- A board with no Done option is a failure that reads no repository
stub_gh
reply 'api graphql -f owner=mark-my-work -F number=2 -f field=Status -f query=*' 0 \
  '{"data":{"organization":{"projectV2":{"id":"PVT_1","field":{"id":"PVTSSF_1","options":[{"id":"o","name":"Backlog"}]}}}}}'
out=$("$SCRIPT" 2>&1); assert_eq "no Done: exits 1" "$?" 1
assert_contains "no Done: says so" "$out" "could not read the option 'Done' of the field 'Status'"
assert_absent  "no Done: reads no repository" "$(calls)" "repo list"

# --- An unknown argument is a usage error, not a run that does nothing
stub_gh
out=$("$SCRIPT" --dryrun 2>&1); assert_eq "unknown argument: exits 2" "$?" 2
assert_contains "unknown argument: names it" "$out" "unknown argument '--dryrun'"
assert_absent "unknown argument: reads nothing" "$(calls)" "api graphql"

# --- The workflow runs the script before the Iteration step, with --dry-run when that input is ticked
wf="$ROOT/.github/workflows/reconcile-issue-labels.yml"
assert_contains "workflow: runs the script" "$(cat "$wf")" "scripts/add-missing-board-items.sh"
# shellcheck disable=SC2016  # the workflow's own text, not an expansion
assert_contains "workflow: passes --dry-run" "$(cat "$wf")" 'if [ "$BOARD_ITEMS_DRY_RUN" = true ]; then args+=(--dry-run); fi'
assert_eq "workflow: adds the items before it sets Iteration" \
  "$(grep -n -e 'scripts/add-missing-board-items.sh' -e 'scripts/set-issue-iteration.sh' "$wf" | head -n 1 | grep -c add-missing)" 1

# --- A read GitHub ends with HTTP 504 fails the run, with what identifies the request
common
reply_first 'api graphql --paginate -f search=repo:mark-my-work/mmw is:issue *' 1 '' "$GATEWAY_TIMEOUT"
out=$("$SCRIPT" 2>&1); assert_eq "504: exits 1" "$?" 1
assert_contains "504: reports the failed request" "$out" "::warning::GitHub API read failed: POST /graphql, page 1; started 2026-12-07 00:26:27.1 +0000; took 10.2s; HTTP 504; X-GitHub-Request-Id AB12:CD34;"
assert_eq "504: searches mmw's issues once, never again, and its pull requests once" "$(calls | grep -c -- '-f search=repo:mark-my-work/mmw ')" 2

finish
