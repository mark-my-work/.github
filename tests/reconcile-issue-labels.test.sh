#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
. "$(dirname "$0")/lib.sh"
SCRIPT="$ROOT/scripts/reconcile-issue-labels.sh"

# search_json <number> ... -> one page of search results with those open issues.
search_json() {
  local numbers
  numbers=$(printf '%s\n' "$@" | grep . | jq -sc 'map({number: tonumber})')
  printf '{"data":{"search":{"issueCount":%s,"pageInfo":{"hasNextPage":false},"nodes":%s}}}' "${TOTAL:-$#}" "${numbers:-[]}"
}
# found <repo> <qualifiers> <number> ...: the search of the repository's open issues with the
# qualifiers finds those issues. Every other search finds none.
found() {
  local repo=$1 qualifiers=$2
  shift 2
  reply_first "api graphql --paginate -f search=repo:mark-my-work/$repo is:issue state:open $qualifiers sort:created-asc -f query=*" 0 "$(search_json "$@")"
}
DEFINED='{"data":{"repository":{"issueFields":{"nodes":[{"name":"Priority"},{"name":"Human Effort"}]}}}}'
EXISTS='{"errors":[{"code":"already_exists"}]}'
HAS_LABELS='[{"name":"Epic"},{"name":"needs-priority"},{"name":"needs-effort"}]'
ADD_EPIC='has:sub-issue -label:Epic'
REMOVE_EPIC='label:Epic no:sub-issue'
ADD_PRIORITY='-label:needs-priority no:field.priority -label:Epic'
REMOVE_PRIORITY='label:needs-priority has:field.priority'
REMOVE_PRIORITY_EPIC='label:needs-priority label:Epic'
ADD_EFFORT='-label:needs-effort no:field.human-effort -label:Epic'
REMOVE_EFFORT='label:needs-effort has:field.human-effort'

common() {
  stub_gh
  reply 'repo list mark-my-work *' 0 '[{"nameWithOwner":"mark-my-work/mmw","hasIssuesEnabled":true},{"nameWithOwner":"mark-my-work/mmw-hr","hasIssuesEnabled":true},{"nameWithOwner":"mark-my-work/.github-template","hasIssuesEnabled":false}]'
  reply 'api repos/*/labels --paginate *' 0 "$HAS_LABELS"
  reply 'api repos/*/labels *' 1 "$EXISTS"
  reply 'issue edit *' 0 ''
  reply 'api graphql -f owner=mark-my-work -f repo=* issueFields*' 0 "$DEFINED"
  reply 'api graphql --paginate -f search=*' 0 "$(search_json)"
}

# --- Epic: added where a search finds an issue with a sub-issue and no Epic, removed where one finds Epic and no sub-issue
common
found mmw "$ADD_EPIC" 1
found mmw "$REMOVE_EPIC" 2
found mmw-hr "$ADD_EPIC" 7
out=$("$SCRIPT" epics 2>&1); assert_eq "epics: exits 0" "$?" 0
log=$(calls)
assert_contains "epics: lists private, unarchived repositories" "$log" "repo list mark-my-work --visibility private --no-archived"
assert_contains "epics: searches for issues to add Epic to" "$log" "-f search=repo:mark-my-work/mmw is:issue state:open has:sub-issue -label:Epic sort:created-asc -f query="
assert_contains "epics: searches for issues to remove Epic from" "$log" "-f search=repo:mark-my-work/mmw is:issue state:open label:Epic no:sub-issue sort:created-asc -f query="
assert_contains "epics: adds Epic in mmw" "$log" "issue edit 1 --repo mark-my-work/mmw --add-label Epic"
assert_contains "epics: removes Epic in mmw" "$log" "issue edit 2 --repo mark-my-work/mmw --remove-label Epic"
assert_contains "epics: reaches the second repository" "$log" "issue edit 7 --repo mark-my-work/mmw-hr --add-label Epic"
assert_eq "epics: edits only what the searches find" "$(grep -c '^issue edit' <<<"$log")" 3
assert_absent  "epics: skips a repository with issues off" "$log" ".github-template"
assert_absent  "epics: creates no label a repository already has" "$log" "-f name=Epic"
assert_absent  "epics: lists no repository's open issues" "$log" "issue list"

# --- Priority: added where a search finds a non-epic with no Priority; removed where one finds Priority set, or an epic
common
found mmw-hr "$ADD_PRIORITY" 5
found mmw "$REMOVE_PRIORITY" 2
found mmw "$REMOVE_PRIORITY_EPIC" 6 2
out=$("$SCRIPT" priority 2>&1); assert_eq "priority: exits 0" "$?" 0
log=$(calls)
assert_contains "priority: searches for issues to flag" "$log" "-f search=repo:mark-my-work/mmw is:issue state:open -label:needs-priority no:field.priority -label:Epic sort:created-asc -f query="
assert_contains "priority: searches for flagged issues with a Priority" "$log" "-f search=repo:mark-my-work/mmw is:issue state:open label:needs-priority has:field.priority sort:created-asc -f query="
assert_contains "priority: searches for flagged epics" "$log" "-f search=repo:mark-my-work/mmw is:issue state:open label:needs-priority label:Epic sort:created-asc -f query="
assert_contains "priority: flags an issue with no Priority" "$log" "issue edit 5 --repo mark-my-work/mmw-hr --add-label needs-priority"
assert_contains "priority: clears the flag once Priority is set" "$log" "issue edit 2 --repo mark-my-work/mmw --remove-label needs-priority"
assert_contains "priority: clears a stale flag from an epic" "$log" "issue edit 6 --repo mark-my-work/mmw --remove-label needs-priority"
assert_eq "priority: edits an issue two searches find once" "$(grep -c '^issue edit 2 ' <<<"$log")" 1
assert_eq "priority: edits only what the searches find" "$(grep -c '^issue edit' <<<"$log")" 3

# --- Effort: the same three searches, for Human Effort
common
found mmw "$ADD_EFFORT" 9
found mmw "$REMOVE_EFFORT" 3
out=$("$SCRIPT" effort 2>&1); assert_eq "effort: exits 0" "$?" 0
log=$(calls)
assert_contains "effort: flags an issue with no Human Effort" "$log" "issue edit 9 --repo mark-my-work/mmw --add-label needs-effort"
assert_contains "effort: clears the flag once Human Effort is set" "$log" "issue edit 3 --repo mark-my-work/mmw --remove-label needs-effort"
assert_contains "effort: searches for flagged epics" "$log" "-f search=repo:mark-my-work/mmw is:issue state:open label:needs-effort label:Epic sort:created-asc -f query="

# --- Two pages of search results are both reconciled
common
reply_first "api graphql --paginate -f search=repo:mark-my-work/mmw is:issue state:open $ADD_EFFORT sort:created-asc *" 0 "$(TOTAL=2 search_json 1)$(TOTAL=2 search_json 8)"
out=$("$SCRIPT" effort 2>&1); assert_eq "pages: exits 0" "$?" 0
log=$(calls)
assert_contains "pages: reconciles the first page" "$log" "issue edit 1 --repo mark-my-work/mmw --add-label needs-effort"
assert_contains "pages: reconciles the second page" "$log" "issue edit 8 --repo mark-my-work/mmw --add-label needs-effort"
assert_absent  "pages: no short-read warning" "$out" "the rest were not reconciled"

# --- Fewer issues read than the search counts is warned
common
reply_first "api graphql --paginate -f search=repo:mark-my-work/mmw is:issue state:open $ADD_EFFORT sort:created-asc *" 0 "$(TOTAL=5 search_json 1)"
out=$("$SCRIPT" effort 2>&1)
assert_contains "short read: warns" "$out" "read 1 of 5 open issues"

# --- One repository's failed search does not stop the others, and the run fails
common
reply_first "api graphql --paginate -f search=repo:mark-my-work/mmw is:issue state:open $ADD_EFFORT sort:created-asc *" 1 '{"message":"boom"}'
found mmw-hr "$ADD_EFFORT" 5
out=$("$SCRIPT" effort 2>&1); assert_eq "isolation: exits 1" "$?" 1
assert_contains "isolation: names the failed repository" "$out" "mark-my-work/mmw: needs-effort reconcile"
assert_contains "isolation: still reconciles the other" "$(calls)" "issue edit 5 --repo mark-my-work/mmw-hr --add-label needs-effort"

# --- Priority and Human Effort: a repository that cannot see the field is left alone
for pair in priority:Priority effort:'Human Effort'; do
  arg=${pair%%:*} field=${pair#*:}
  common
  reply_first 'api graphql -f owner=mark-my-work -f repo=mmw-hr *issueFields*' 0 '{"data":{"repository":{"issueFields":{"nodes":[]}}}}'
  out=$("$SCRIPT" "$arg" 2>&1); assert_eq "$arg guard: exits 1" "$?" 1
  assert_contains "$arg guard: says the field is not visible" "$out" "mark-my-work/mmw-hr: no issue field named '$field' is visible"
  assert_absent "$arg guard: searches nothing there" "$(calls)" "search=repo:mark-my-work/mmw-hr "
  assert_contains "$arg guard: still searches the other repository" "$(calls)" "search=repo:mark-my-work/mmw "
done

# --- An unreadable field list is reported as that, not as a missing field
common
reply_first 'api graphql -f owner=mark-my-work -f repo=mmw-hr *issueFields*' 1 '{"message":"Bad gateway"}'
out=$("$SCRIPT" effort 2>&1); assert_eq "field read: exits 1" "$?" 1
assert_contains "field read: says the read failed" "$out" "mark-my-work/mmw-hr: could not read the issue field definitions"
assert_absent "field read: does not blame the field" "$out" "mmw-hr: no issue field named"

# --- A failed add is a failure
common
found mmw-hr "$ADD_EFFORT" 5
reply_first 'issue edit 5 *' 1 ''
out=$("$SCRIPT" effort 2>&1); assert_eq "failed add: exits 1" "$?" 1
assert_contains "failed add: is recorded" "$out" "mark-my-work/mmw-hr: needs-effort reconcile"

# --- A removal that fails because the label is already gone is not a failure, and says so
common
found mmw "$REMOVE_EPIC" 2
reply_first 'issue edit 2 *' 1 ''
reply_first 'issue view 2 *' 0 '{"labels":[]}'
out=$("$SCRIPT" epics 2>&1); assert_eq "concurrent removal: exits 0" "$?" 0
assert_contains "concurrent removal: re-reads the issue" "$(calls)" "issue view 2 --repo mark-my-work/mmw --json labels"
assert_contains "concurrent removal: says so" "$out" "mark-my-work/mmw#2: Epic no longer present"

# --- A missing label is created; a failure to create it is reported with gh's reason
common
reply_first 'api repos/*/labels --paginate *' 0 '[]'
reply_first 'api repos/mark-my-work/mmw/labels -f *' 0 '{}'
reply_first 'api repos/mark-my-work/mmw-hr/labels -f *' 1 '' 'Post "https://api.github.com/x": proxyconnect tcp: connection refused'
out=$("$SCRIPT" epics 2>&1); assert_eq "labels: exits 1" "$?" 1
assert_contains "labels: creates a missing label" "$(calls)" "api repos/mark-my-work/mmw/labels -f name=Epic"
assert_contains "labels: reports the failure" "$out" "mark-my-work/mmw-hr: Epic label"
assert_contains "labels: keeps gh's reason" "$out" "connection refused"

# --- Searches that find nothing change nothing
common
out=$("$SCRIPT" 2>&1); assert_eq "nothing found: exits 0" "$?" 0
assert_absent "nothing found: changes nothing" "$(calls)" "issue edit"

# --- No repositories listed is a failure, not a clean run
stub_gh
reply 'repo list mark-my-work *' 0 '[]'
out=$("$SCRIPT" 2>&1); assert_eq "empty listing: exits 1" "$?" 1

# --- An unknown argument is a usage error, not a run that does nothing
stub_gh
out=$("$SCRIPT" epic 2>&1); assert_eq "unknown argument: exits 2" "$?" 2
assert_contains "unknown argument: names it" "$out" "unknown argument 'epic'"
assert_absent "unknown argument: lists nothing" "$(calls)" "repo list"

# --- The workflow passes each ticked input as its argument
wf="$ROOT/.github/workflows/reconcile-issue-labels.yml"
for pair in EPICS:epics PRIORITY:priority EFFORT:effort; do
  assert_contains "workflow: maps ${pair%%:*}" "$(cat "$wf")" "if [ \"\$${pair%%:*}\" = true ]; then selected+=(${pair#*:}); fi"
done

# --- A search GitHub ends with HTTP 504 fails the run, with what identifies the request
common
reply_first "api graphql --paginate -f search=repo:mark-my-work/mmw is:issue state:open $ADD_PRIORITY sort:created-asc *" 1 '' "$GATEWAY_TIMEOUT"
found mmw-hr "$ADD_PRIORITY" 5
out=$("$SCRIPT" priority 2>&1); assert_eq "504: exits 1" "$?" 1
assert_contains "504: reports the failed request" "$out" "::warning::GitHub API read failed: POST /graphql, page 1; started 2026-12-07 00:26:27.1 +0000; took 10.2s; HTTP 504; X-GitHub-Request-Id AB12:CD34;"
assert_contains "504: records the failure" "$out" "mark-my-work/mmw: needs-priority reconcile"
assert_eq "504: searches once, never again" "$(calls | grep -c -- "-f search=repo:mark-my-work/mmw is:issue state:open $ADD_PRIORITY ")" 1
assert_contains "504: still reconciles the other repository" "$(calls)" "issue edit 5 --repo mark-my-work/mmw-hr --add-label needs-priority"

finish
