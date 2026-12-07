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

# --- A 504 then a success: the read is run again, and the failed request is reported
stub_gh
reply 'api graphql -f query=*' 0 '{"data":{"viewer":{"login":"dcherk"}}}'
reply_once 'api graphql -f query=*' 1 '{"message":"timeout"}' "$(failed_request '504 Gateway Timeout' 'CB0E:3DAB88:1C0D7C4')"
out=$(gh_read api graphql -f query='query { viewer { login } }' 2>"$STUB_DIR/stderr"); assert_eq "504 then success: returns 0" "$?" 0
err=$(cat "$STUB_DIR/stderr")
assert_eq "504 then success: prints the second attempt's output" "$out" '{"data":{"viewer":{"login":"dcherk"}}}'
assert_eq "504 then success: two requests" "$(calls | grep -c .)" 2
assert_contains "504 then success: warns of the attempt" "$err" "::warning::GitHub API read failed, attempt 1 of 3: POST /graphql;"
assert_contains "504 then success: states when it started" "$err" "started 2026-12-06 12:12:30.0576326 +0000;"
assert_contains "504 then success: states how long it took" "$err" "took 10.84s;"
assert_contains "504 then success: states the status" "$err" "HTTP 504;"
assert_contains "504 then success: states the request id" "$err" "X-GitHub-Request-Id CB0E:3DAB88:1C0D7C4;"
assert_contains "504 then success: states gh's message" "$err" "gh: HTTP 504;"
assert_contains "504 then success: states the response body" "$err" "response: { \"message\": \"We couldn't respond to your request in time.\" }"
assert_absent "504 then success: never prints the token" "$err" "SECRET-TOKEN"
assert_absent "504 then success: never prints the request body" "$err" "viewer { login }"

# --- 502 and 503 are run again too
for status in '502 Bad Gateway' '503 Service Unavailable'; do
  stub_gh
  reply 'api graphql -f query=*' 0 '{"data":{}}'
  reply_once 'api graphql -f query=*' 1 '{}' "$(failed_request "$status" X)"
  gh_read api graphql -f query=q >/dev/null 2>&1; assert_eq "${status%% *}: run again, then returns 0" "$?" 0
  assert_eq "${status%% *}: two requests" "$(calls | grep -c .)" 2
done

# --- A 504 on every attempt: GH_READ_ATTEMPTS requests, a warning each, and gh's exit status
stub_gh
reply 'api graphql -f query=*' 1 '{}' "$(failed_request '504 Gateway Timeout' X)"
gh_read api graphql -f query=q >/dev/null 2>"$STUB_DIR/stderr"; assert_eq "504 throughout: returns gh's status" "$?" 1
err=$(cat "$STUB_DIR/stderr")
assert_eq "504 throughout: three requests" "$(calls | grep -c .)" 3
assert_contains "504 throughout: warns of the first attempt" "$err" "attempt 1 of 3"
assert_contains "504 throughout: warns of the last attempt" "$err" "attempt 3 of 3"
assert_eq "504 throughout: says it runs again only between attempts" "$(grep -c 'Running the read again' <<<"$err")" 2

# --- Any other status is reported and not run again
stub_gh
reply 'api *' 1 '{"message":"Not Found"}' "$(failed_request '404 Not Found' X)"
gh_read api repos/mark-my-work/none >/dev/null 2>"$STUB_DIR/stderr"; assert_eq "404: returns gh's status" "$?" 1
assert_eq "404: one request" "$(calls | grep -c .)" 1
assert_contains "404: warns with the status" "$(cat "$STUB_DIR/stderr")" "HTTP 404;"

# --- No response at all is reported and not run again
stub_gh
reply 'api *' 1 '' "$(printf '%s\n' '* Request at 2026-12-06 12:12:30.05 +0000 UTC m=+0.1' '> GET /user HTTP/1.1' '' 'gh: error connecting to api.github.com')"
gh_read api user >/dev/null 2>"$STUB_DIR/stderr"; assert_eq "no response: returns gh's status" "$?" 1
err=$(cat "$STUB_DIR/stderr")
assert_eq "no response: one request" "$(calls | grep -c .)" 1
assert_contains "no response: says so" "$err" "HTTP no response; X-GitHub-Request-Id none; gh: error connecting to api.github.com; response: none"

# --- The debug file is removed whatever the outcome
stub_gh
debug_dir=$(mktemp -d)
reply 'api graphql -f query=*' 1 '{}' "$(failed_request '504 Gateway Timeout' X)"
TMPDIR=$debug_dir gh_read api graphql -f query=q >/dev/null 2>&1
reply_first 'api graphql -f query=*' 0 '{}'
TMPDIR=$debug_dir gh_read api graphql -f query=q >/dev/null 2>&1
assert_eq "cleanup: leaves no debug file" "$(find "$debug_dir" -type f | wc -l)" 0

finish
