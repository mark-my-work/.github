#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
. "$(dirname "$0")/lib.sh"
# shellcheck source=../scripts/gh-read.sh
. "$ROOT/scripts/gh-read.sh"

# failed_request <status line> [<request id>]: the stderr of gh with GH_DEBUG=api for one
# request that failed, as gh writes it.
failed_request() {
  printf '%s\n' \
    '* Request at 2026-12-06 12:12:30.0576326 +0000 UTC m=+0.144709924' \
    '* Request to https://api.github.com/graphql' \
    '> POST /graphql HTTP/1.1' \
    '> Authorization: token SECRET-TOKEN' \
    '' \
    '{' '  "query": "query { viewer { login } }"' '}' \
    '' \
    "< HTTP/2.0 $1"
  [ $# -lt 2 ] || printf '< X-Github-Request-Id: %s\n' "$2"
  printf '%s\n' \
    '' \
    '{' '  "message": "We couldn'"'"'t respond to your request in time."' '}' \
    '' \
    '* Request took 10.84s' \
    "gh: HTTP ${1%% *}"
}

# --- A read that succeeds prints gh's output and nothing else
stub_gh
reply 'api graphql -f query=*' 0 '{"data":{"viewer":{"login":"dcherk"}}}'
out=$(gh_read api graphql -f query='query { viewer { login } }' 2>"$STUB_DIR/stderr"); assert_eq "success: returns 0" "$?" 0
assert_eq "success: prints gh's output" "$out" '{"data":{"viewer":{"login":"dcherk"}}}'
assert_eq "success: writes nothing to stderr" "$(cat "$STUB_DIR/stderr")" ""
assert_eq "success: one request" "$(calls | grep -c .)" 1

# --- A 504 is reported with what identifies the request, and the read is not run again
stub_gh
reply 'api graphql -f query=*' 1 '{"message":"timeout"}' "$(failed_request '504 Gateway Timeout' 'CB0E:3DAB88:1C0D7C4')"
gh_read api graphql -f query='query { viewer { login } }' >/dev/null 2>"$STUB_DIR/stderr"; assert_eq "504: returns gh's status" "$?" 1
err=$(cat "$STUB_DIR/stderr")
assert_eq "504: one request, never run again" "$(calls | grep -c .)" 1
assert_contains "504: warns of the failed read" "$err" "::warning::GitHub API read failed: POST /graphql, page 1;"
assert_contains "504: states when it started" "$err" "started 2026-12-06 12:12:30.0576326 +0000;"
assert_contains "504: states how long it took" "$err" "took 10.84s;"
assert_contains "504: states the status" "$err" "HTTP 504;"
assert_contains "504: states the request id" "$err" "X-GitHub-Request-Id CB0E:3DAB88:1C0D7C4;"
assert_contains "504: states gh's message" "$err" "gh: HTTP 504;"
assert_contains "504: states the response body" "$err" "response: { \"message\": \"We couldn't respond to your request in time.\" }"
assert_absent "504: never prints the token" "$err" "SECRET-TOKEN"
assert_absent "504: never prints the request body" "$err" "viewer { login }"

# --- Another status is reported the same way
stub_gh
reply 'api *' 1 '{"message":"Not Found"}' "$(failed_request '404 Not Found' X)"
gh_read api repos/mark-my-work/none >/dev/null 2>"$STUB_DIR/stderr"; assert_eq "404: returns gh's status" "$?" 1
assert_eq "404: one request" "$(calls | grep -c .)" 1
assert_contains "404: warns with the status" "$(cat "$STUB_DIR/stderr")" "HTTP 404;"

# --- No response at all is reported
stub_gh
reply 'api *' 1 '' "$(printf '%s\n' '* Request at 2026-12-06 12:12:30.05 +0000 UTC m=+0.1' '> GET /user HTTP/1.1' '' 'gh: error connecting to api.github.com')"
gh_read api user >/dev/null 2>"$STUB_DIR/stderr"; assert_eq "no response: returns gh's status" "$?" 1
err=$(cat "$STUB_DIR/stderr")
assert_eq "no response: one request" "$(calls | grep -c .)" 1
assert_contains "no response: says so" "$err" "HTTP no response; X-GitHub-Request-Id none; gh: error connecting to api.github.com; response: none"

# --- GitHub's HTML error page, with \r\n line endings, is reported on the warning's one line, as its text
stub_gh
html_page=$(printf '%s\r\n' '<!DOCTYPE html>' '<!--' '' 'Hello future GitHubber! I bet you are here to remove those nasty inline styles,' 'DRY up these templates and make them nice and re-usable, right?' '-->' \
  '<html>' '<head>' '<title>Unicorn! &middot; GitHub</title>' '<style type="text/css" media="screen">' 'body { background-color: #f1f1f1; }' '</style>' '</head>' \
  '<body>' '<p><strong>We couldn&#39;t respond to your request in time.</strong></p>' '<p>Sorry about that. Please try refreshing.</p>' '</body>' '</html>')
reply 'api graphql -f query=*' 1 '' "$(printf '%s\n' '* Request at 2026-12-07 15:11:34.09 +0000 UTC m=+0.1' '> POST /graphql HTTP/1.1' '' '< HTTP/2.0 504 Gateway Timeout' '' "$html_page" '' '* Request took 11.07s' 'gh: HTTP 504')"
gh_read api graphql -f query=q >/dev/null 2>"$STUB_DIR/stderr"
err=$(cat "$STUB_DIR/stderr")
assert_eq "HTML page: one line" "$(grep -c . <<<"$err")" 1
assert_absent "HTML page: no carriage return" "$err" $'\r'
assert_contains "HTML page: keeps the page's text" "$err" "We couldn&#39;t respond to your request in time. Sorry about that. Please try refreshing."
assert_absent "HTML page: drops the comment" "$err" "Hello future GitHubber"
assert_absent "HTML page: drops the style sheet" "$err" "background-color"
assert_absent "HTML page: drops the markup" "$err" "<p>"

# --- A paginated read that fails on its second page says so
stub_gh
reply 'api graphql --paginate *' 1 '' "$(printf '%s\n' '* Request at 2026-12-07 15:11:30.00 +0000 UTC m=+0.1' '> POST /graphql HTTP/1.1' '' '< HTTP/2.0 200 OK' '' '{"data":{}}' '' '* Request took 1.9s' \
  "$(failed_request '504 Gateway Timeout' AB12)")"
gh_read api graphql --paginate -f query=q >/dev/null 2>"$STUB_DIR/stderr"
assert_contains "second page: names the page" "$(cat "$STUB_DIR/stderr")" "POST /graphql, page 2; started 2026-12-06 12:12:30.0576326 +0000; took 10.84s; HTTP 504;"

# --- The debug file is removed whatever the outcome
stub_gh
debug_dir=$(mktemp -d)
reply 'api graphql -f query=*' 1 '{}' "$(failed_request '504 Gateway Timeout' X)"
TMPDIR=$debug_dir gh_read api graphql -f query=q >/dev/null 2>&1
reply_first 'api graphql -f query=*' 0 '{}'
TMPDIR=$debug_dir gh_read api graphql -f query=q >/dev/null 2>&1
assert_eq "cleanup: leaves no debug file" "$(find "$debug_dir" -type f | wc -l)" 0

finish
