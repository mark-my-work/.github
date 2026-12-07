#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
. "$(dirname "$0")/lib.sh"
SCRIPT="$ROOT/scripts/set-issue-points.sh"

# issues_json <number>:<Human Effort>:<Implementation Risk>:<Points> ... -> one page of search results.
# An empty part is a blank field.
issues_json() {
  local spec nodes=() n e r p
  for spec in "$@"; do
    IFS=: read -r n e r p <<<"$spec"
    nodes+=("$(jq -cn --argjson n "$n" --arg e "$e" --arg r "$r" --arg p "$p" '{number: $n, id: ("I_\($n)"),
      issueFieldValues: {totalCount: 0, nodes: (
        [ (if $e != "" then {name: $e, field: {name: "Human Effort"}} else empty end),
          (if $r != "" then {name: $r, field: {name: "Implementation Risk"}} else empty end),
          (if $p != "" then {value: ($p | tonumber), field: {name: "Points"}} else empty end),
          {} ])}}')")
  done
  printf '{"data":{"search":{"issueCount":%s,"pageInfo":{"hasNextPage":false},"nodes":[%s]}}}' "${TOTAL:-${#nodes[@]}}" "$(IFS=,; echo "${nodes[*]}")"
}
FIELDS='{"data":{"repository":{"issueFields":{"nodes":[{"id":"IFN_points","name":"Points"},{}]}}}}'

common() {
  stub_gh
  reply 'repo list mark-my-work *' 0 '[{"nameWithOwner":"mark-my-work/mmw","hasIssuesEnabled":true},{"nameWithOwner":"mark-my-work/mmw-hr","hasIssuesEnabled":true},{"nameWithOwner":"mark-my-work/.github-template","hasIssuesEnabled":false}]'
  reply 'api graphql -f owner=mark-my-work -f repo=* issueFields*' 0 "$FIELDS"
  reply 'api graphql -f issue=*' 0 '{"data":{}}'
}

# --- Points is the product of the two weights, set only where blank and both fields are set
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(issues_json 1:Low:Low: 2:Medium:High: 3:High:High: 4:High:Medium:7 5:Low:: 6::High: 7:::)"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json 9:High:Low:)"
out=$("$SCRIPT" 2>&1); assert_eq "weights: exits 0" "$?" 0
log=$(calls)
assert_contains "weights: Low x Low is 1" "$log" "-f issue=I_1 -f field=IFN_points -F points=1"
assert_contains "weights: Medium x High is 8" "$log" "-f issue=I_2 -f field=IFN_points -F points=8"
assert_contains "weights: High x High is 12" "$log" "-f issue=I_3 -f field=IFN_points -F points=12"
assert_contains "weights: reaches the second repository" "$log" "-f issue=I_9 -f field=IFN_points -F points=3"
assert_absent  "weights: leaves a Points already set" "$log" "-f issue=I_4 "
assert_absent  "weights: skips a blank Implementation Risk" "$log" "-f issue=I_5 "
assert_absent  "weights: skips a blank Human Effort" "$log" "-f issue=I_6 "
assert_absent  "weights: skips both blank" "$log" "-f issue=I_7 "
assert_absent  "weights: skips a repository with issues off" "$log" ".github-template"
assert_contains "weights: reports each value set" "$out" "mark-my-work/mmw#2: Points 8"
assert_contains "weights: searches for the issues due for Points" "$log" "api graphql --paginate -f search=repo:mark-my-work/mmw is:issue no:field.points -label:Epic has:field.human-effort has:field.implementation-risk sort:created-asc -f query="
assert_absent  "weights: reads no repository's whole issue list" "$log" "issues(first:"

# --- A dry run reports and writes nothing
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(issues_json 1:Medium:Medium:)"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json)"
out=$("$SCRIPT" --dry-run 2>&1); assert_eq "dry run: exits 0" "$?" 0
assert_contains "dry run: says what it would set" "$out" "mark-my-work/mmw#1: would set Points 4 (Medium x Medium)"
assert_absent  "dry run: writes nothing" "$(calls)" "api graphql -f issue="

# --- Two pages of issues are both read
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(TOTAL=2 issues_json 1:Low:Low:)$(TOTAL=2 issues_json 8:Low:High:)"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json)"
out=$("$SCRIPT" 2>&1); assert_eq "pages: exits 0" "$?" 0
assert_contains "pages: sets the second page" "$(calls)" "-f issue=I_8 -f field=IFN_points -F points=4"
assert_absent  "pages: no short-read warning" "$out" "issues; the rest"

# --- Fewer issues read than exist is warned
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(TOTAL=5 issues_json 1:Low:Low:)"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json)"
out=$("$SCRIPT" 2>&1)
assert_contains "short read: warns" "$out" "read 1 of 5 issues"

# --- A repository that cannot see the Points field is reported and left alone
common
reply_first 'api graphql -f owner=mark-my-work -f repo=mmw-hr *issueFields*' 0 '{"data":{"repository":{"issueFields":{"nodes":[]}}}}'
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(issues_json 1:Low:Low:)"
out=$("$SCRIPT" 2>&1); assert_eq "field guard: exits 1" "$?" 1
assert_contains "field guard: says the field is not visible" "$out" "mark-my-work/mmw-hr: no issue field named 'Points' is visible"
assert_absent  "field guard: reads nothing there" "$(calls)" "search=repo:mark-my-work/mmw-hr "
assert_contains "field guard: still sets the other repository" "$(calls)" "-f issue=I_1 "

# --- An unreadable field list is reported as that, not as a missing field
common
reply_first 'api graphql -f owner=mark-my-work -f repo=mmw-hr *issueFields*' 1 '{"message":"Bad gateway"}'
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(issues_json)"
out=$("$SCRIPT" 2>&1); assert_eq "field read: exits 1" "$?" 1
assert_contains "field read: says the read failed" "$out" "mark-my-work/mmw-hr: could not read the issue field definitions"

# --- One repository's failed read does not stop the others, and the run fails
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 1 '{"message":"boom"}'
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json 5:High:High:)"
out=$("$SCRIPT" 2>&1); assert_eq "isolation: exits 1" "$?" 1
assert_contains "isolation: names the failed repository" "$out" "mark-my-work/mmw: could not read the issues"
assert_contains "isolation: still sets the other" "$(calls)" "-f issue=I_5 -f field=IFN_points -F points=12"

# --- A failed write is a failure, and the rest are still written
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(issues_json 1:Low:Low: 2:Low:Medium:)"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json)"
reply_first 'api graphql -f issue=I_1 *' 1 '{"message":"Resource not accessible by integration"}'
out=$("$SCRIPT" 2>&1); assert_eq "failed write: exits 1" "$?" 1
assert_contains "failed write: names the issue" "$out" "mark-my-work/mmw#1: failed to set Points 1"
assert_contains "failed write: is recorded" "$out" "mark-my-work/mmw: Points"
assert_contains "failed write: still writes the next" "$(calls)" "-f issue=I_2 "

# --- An option with no weight is reported, not guessed
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 0 "$(issues_json 1:Huge:Low:)"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json)"
out=$("$SCRIPT" 2>&1); assert_eq "unknown option: exits 1" "$?" 1
assert_contains "unknown option: names it" "$out" "no weight for Human Effort 'Huge'"
assert_absent  "unknown option: writes nothing" "$(calls)" "api graphql -f issue="

# --- No repositories listed is a failure, not a clean run
stub_gh
reply 'repo list mark-my-work *' 0 '[]'
out=$("$SCRIPT" 2>&1); assert_eq "empty listing: exits 1" "$?" 1

# --- An unknown argument is a usage error, not a run that does nothing
stub_gh
out=$("$SCRIPT" --dryrun 2>&1); assert_eq "unknown argument: exits 2" "$?" 2
assert_contains "unknown argument: names it" "$out" "unknown argument '--dryrun'"
assert_absent "unknown argument: lists nothing" "$(calls)" "repo list"

# --- The workflow runs the script, with --dry-run when that input is ticked
wf="$ROOT/.github/workflows/reconcile-issue-labels.yml"
assert_contains "workflow: runs the script" "$(cat "$wf")" "scripts/set-issue-points.sh"
# shellcheck disable=SC2016  # the workflow's own text, not an expansion
assert_contains "workflow: passes --dry-run" "$(cat "$wf")" 'if [ "$POINTS_DRY_RUN" = true ]; then args+=(--dry-run); fi'

# --- A read GitHub ends with HTTP 504 fails the run, with what identifies the request
common
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw *' 1 '' "$GATEWAY_TIMEOUT"
reply 'api graphql --paginate -f search=repo:mark-my-work/mmw-hr *' 0 "$(issues_json 9:High:Low:)"
out=$("$SCRIPT" 2>&1); assert_eq "504: exits 1" "$?" 1
assert_contains "504: reports the failed request" "$out" "::warning::GitHub API read failed: POST /graphql, page 1; started 2026-12-07 00:26:27.1 +0000; took 10.2s; HTTP 504; X-GitHub-Request-Id AB12:CD34;"
assert_contains "504: records the failure" "$out" "mark-my-work/mmw: could not read the issues and their field values"
assert_eq "504: reads once, never again" "$(calls | grep -c 'api graphql --paginate -f search=repo:mark-my-work/mmw ')" 1
assert_contains "504: still sets Points in the next repository" "$(calls)" "-f issue=I_9 -f field=IFN_points -F points=3"

finish
