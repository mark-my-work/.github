#!/usr/bin/env bash
# Keeps three labels correct on every open issue in every private repository of mark-my-work:
#   Epic           <=> the issue has at least one sub-issue
#   needs-priority <=> the issue has no Priority        (epics exempt)
#   needs-effort   <=> the issue has no Human Effort    (epics exempt)
# Usage: reconcile-issue-labels.sh [epics] [priority] [effort]   (no arguments: all three)
# Needs GH_TOKEN with Issues: write on every repository: the MMW Automation app's token.
#
# It finds the issues whose label is wrong with GitHub's issue search, one search for each
# correction, so a run reads no issue whose labels are right: a read of every open issue ran
# into HTTP 504 responses (mark-my-work/mmw#1367).
#
# One failure never stops the rest: each repository and each reconcile is isolated, every
# failed read or write is recorded, and the script exits 1 at the end if any happened.
# Label names are compared without regard to case, as GitHub compares them.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR
. "$(dirname "${BASH_SOURCE[0]}")/gh-read.sh"

OWNER=mark-my-work
EPIC_LABEL=Epic
PRIORITY_FIELD=Priority
EFFORT_FIELD='Human Effort'

failures=()
record_failure() { failures+=("$1"); echo "::error::$1"; }

list_repos() {
  gh_read repo list "$OWNER" --visibility private --no-archived --limit 1000 \
    --json nameWithOwner,hasIssuesEnabled \
    --jq '.[] | select(.hasIssuesEnabled) | .nameWithOwner'
}

# The repository's label names, lower-cased and newline-delimited, read once per repository.
declare -A LABELS=()
read_labels() {
  local repo=$1 names
  [ -z "${LABELS[$repo]+set}" ] || return 0
  names=$(gh_read api "repos/$repo/labels" --paginate --jq '.[].name | ascii_downcase') || return 1
  LABELS[$repo]=$'\n'"$names"$'\n'
}

# Creates the label if the repository lacks it; never changes an existing one.
ensure_label() {
  local repo=$1 name=$2 color=$3 description=$4 resp err
  if read_labels "$repo" && [[ ${LABELS[$repo]} == *$'\n'"${name,,}"$'\n'* ]]; then
    return 0
  fi
  err=$(mktemp)
  if ! resp=$(gh api "repos/$repo/labels" -f name="$name" -f color="$color" -f description="$description" 2>"$err"); then
    if jq -e 'any(.errors[]?; .code == "already_exists")' <<<"$resp" >/dev/null 2>&1; then
      rm -f "$err"
      return 0
    fi
    echo "::warning::$repo: could not ensure label '$name': ${resp:0:300} $(head -c 300 "$err")"
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
}

# edit_label <repo> <number> add|remove <label>. A removal that fails because someone
# removed the label in the meantime is the wanted end state, not a failure.
edit_label() {
  local repo=$1 number=$2 action=$3 label=$4 present
  if gh issue edit "$number" --repo "$repo" "--$action-label" "$label" >/dev/null; then
    echo "$repo#$number: ${action} $label"
    return 0
  fi
  if [ "$action" = remove ]; then
    present=$(LABEL=$label gh_read issue view "$number" --repo "$repo" --json labels \
      --jq 'any(.labels[].name; ascii_downcase == (env.LABEL | ascii_downcase))' 2>/dev/null || true)
    if [ "$present" != true ]; then
      echo "$repo#$number: $label no longer present (concurrent removal, or state unreadable) -- treating removal as done."
      return 0
    fi
  fi
  echo "::warning::$repo#$number: failed to $action $label"
  return 1
}

# search_field <field name>: the name the issue search uses for the field, as in
# field.human-effort: lower-case, with each space a hyphen.
search_field() { local name=${1,,}; printf 'field.%s' "${name// /-}"; }

# search_open <repo> <qualifiers>: prints the number of each open issue in the repository that
# the issue search finds with the qualifiers, one per line. Without a sort order, a search of
# more than one page returns some issues twice.
search_open() {
  local repo=$1 qualifiers=$2 raw total read
  # shellcheck disable=SC2016  # $search and $endCursor are GraphQL variables
  raw=$(gh_read api graphql --paginate -f search="repo:$repo is:issue state:open $qualifiers sort:created-asc" -f query='
      query($search: String!, $endCursor: String) {
        search(type: ISSUE_ADVANCED, query: $search, first: 100, after: $endCursor) {
          issueCount
          pageInfo { hasNextPage endCursor }
          nodes { ... on Issue { number } }
        }
      }') || return 1
  total=$(jq -s '.[0].data.search.issueCount // 0' <<<"$raw")
  read=$(jq -s '[.[].data.search.nodes[]] | length' <<<"$raw")
  [ "$read" -ge "$total" ] || echo "::warning::$repo: the search '$qualifiers' read $read of $total open issues; the rest were not reconciled this run." >&2
  jq -r '.data.search.nodes[].number' <<<"$raw" | sort -un
}

# relabel <repo> add|remove <label> <qualifiers>...: adds the label to, or removes it from, each
# open issue that a search with any of the qualifiers finds.
relabel() {
  local repo=$1 action=$2 label=$3 qualifiers found numbers="" number failed=0
  shift 3
  for qualifiers in "$@"; do
    found=$(search_open "$repo" "$qualifiers") || return 1
    numbers+="$found"$'\n'
  done
  while read -r number; do
    edit_label "$repo" "$number" "$action" "$label" || failed=1
  done < <(grep . <<<"$numbers" | sort -un)
  return "$failed"
}

reconcile_epics() {
  local repo=$1 failed=0
  relabel "$repo" add "$EPIC_LABEL" "has:sub-issue -label:$EPIC_LABEL" || failed=1
  relabel "$repo" remove "$EPIC_LABEL" "label:$EPIC_LABEL no:sub-issue" || failed=1
  return "$failed"
}

# reconcile_flag <repo> <field> <flag>: the flag is on each open issue that is not an epic and
# has no value in the field, and on no other open issue.
reconcile_flag() {
  local repo=$1 field=$2 flag=$3 failed=0
  relabel "$repo" add "$flag" "-label:$flag no:$(search_field "$field") -label:$EPIC_LABEL" || failed=1
  relabel "$repo" remove "$flag" "label:$flag has:$(search_field "$field")" "label:$flag label:$EPIC_LABEL" || failed=1
  return "$failed"
}

# Returns 0 when the repository can see the field, 1 when it cannot, 2 when the read failed.
field_defined() {
  local repo=$1 field=$2 fields
  # shellcheck disable=SC2016  # GraphQL variables
  fields=$(gh_read api graphql -f owner="${repo%/*}" -f repo="${repo#*/}" -f query='
      query($owner: String!, $repo: String!) {
        repository(owner: $owner, name: $repo) { issueFields(first: 100) { nodes { ... on IssueFieldSingleSelect { name } } } }
      }') || return 2
  jq -e --arg f "$field" 'any(.data.repository.issueFields.nodes[]?; .name == $f)' <<<"$fields" >/dev/null || return 1
}

main() {
  local arg want=() repos repo rc field flag color description
  for arg in "$@"; do
    case $arg in
      epics|priority|effort) want+=("$arg") ;;
      *) echo "usage: reconcile-issue-labels.sh [epics] [priority] [effort] -- unknown argument '$arg'" >&2; exit 2 ;;
    esac
  done
  [ "${#want[@]}" -gt 0 ] || want=(epics priority effort)
  local wants=" ${want[*]} "

  if ! repos=$(list_repos) || [ -z "$repos" ]; then
    echo "::error::could not list $OWNER's repositories, or found none."
    exit 1
  fi
  echo "Repositories: $(paste -sd' ' <<<"$repos")"

  if [[ $wants == *" epics "* ]]; then
    while read -r repo; do
      ensure_label "$repo" "$EPIC_LABEL" 00ff00 "Has sub-issues (auto-managed by reconcile-issue-labels in mark-my-work/.github)" \
        || record_failure "$repo: Epic label"
      reconcile_epics "$repo" || record_failure "$repo: Epic reconcile"
    done <<<"$repos"
  fi

  for arg in priority effort; do
    [[ $wants == *" $arg "* ]] || continue
    if [ "$arg" = priority ]; then
      field=$PRIORITY_FIELD flag=needs-priority color=D93F0B description="Open issue has no Priority set (auto-managed by reconcile-issue-labels in mark-my-work/.github)"
    else
      field=$EFFORT_FIELD flag=needs-effort color=FBCA04 description="Open issue has no Human Effort set (auto-managed by reconcile-issue-labels in mark-my-work/.github)"
    fi
    while read -r repo; do
      ensure_label "$repo" "$flag" "$color" "$description" || record_failure "$repo: $flag label"
      field_defined "$repo" "$field"; rc=$?
      if [ "$rc" -eq 2 ]; then
        record_failure "$repo: could not read the issue field definitions; $flag left unchanged there."
        continue
      elif [ "$rc" -eq 1 ]; then
        record_failure "$repo: no issue field named '$field' is visible; $flag left unchanged there."
        continue
      fi
      reconcile_flag "$repo" "$field" "$flag" || record_failure "$repo: $flag reconcile"
    done <<<"$repos"
  done

  if [ "${#failures[@]}" -gt 0 ]; then
    echo "::error::${#failures[@]} reconcile failure(s): $(printf '%s; ' "${failures[@]}")"
    exit 1
  fi
  echo "All reconciles succeeded."
}

main "$@"
