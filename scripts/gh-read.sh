# shellcheck shell=bash
# Sourced by the scripts that read through GitHub's API: gh_read <gh arguments> runs one read
# and prints what gh prints on stdout.
#
# When the read fails, gh_read writes a workflow warning to stderr that states, for the request
# that failed: when it started, how long it took, its HTTP status, its X-GitHub-Request-Id,
# which GitHub Support can use to find the request, and the start of the response body.
# gh's own error message says only "HTTP 504", which shows neither whether GitHub ended a slow
# request nor which request it was (mark-my-work/mmw#1367).
#
# A read that fails with HTTP 502, 503 or 504 is run again, from its first page, up to
# GH_READ_ATTEMPTS attempts in all, after waiting GH_READ_PAUSE_SECONDS times the number of
# attempts made so far. A read that fails with any other status, or with no response, is not
# run again: such a failure does not go away by waiting.
#
# Call gh_read for a read only. A write that GitHub applied before the request failed would be
# applied again.

GH_READ_ATTEMPTS=3
GH_READ_PAUSE_SECONDS=${GH_READ_PAUSE_SECONDS:-15}   # set to 0 only by the tests

gh_read() {
  local debug out rc attempt=1 status
  debug=$(mktemp)
  while :; do
    # GH_DEBUG=api makes gh write each request and response to stderr, the token included:
    # the file is readable by its owner alone, and only the response's lines are printed.
    out=$(GH_DEBUG=api gh "$@" 2>"$debug"); rc=$?
    if [ "$rc" -eq 0 ]; then
      rm -f "$debug"
      printf '%s\n' "$out"
      return 0
    fi
    status=$(gh_read_report "$debug" "$attempt")
    case $status in
      502|503|504) [ "$attempt" -lt "$GH_READ_ATTEMPTS" ] || break ;;
      *) break ;;
    esac
    echo "Running the read again in $((attempt * GH_READ_PAUSE_SECONDS)) seconds." >&2
    sleep "$((attempt * GH_READ_PAUSE_SECONDS))"
    attempt=$((attempt + 1))
  done
  rm -f "$debug"
  return "$rc"
}

# gh_read_report <debug file> <attempt>: writes the warning for the last request in the debug
# file to stderr, and prints that request's HTTP status, or nothing when it got no response.
gh_read_report() {
  local debug=$1 attempt=$2 block started target took status request_id body message
  # The last request's lines: from its "* Request at" line to the end of the file.
  block=$(awk '/^\* Request at /{n=NR} {line[NR]=$0} END{for(i=n;i<=NR;i++) if(n) print line[i]}' "$debug")
  started=$(sed -n 's/^\* Request at \([0-9-]* [0-9:.]* [-+][0-9]*\).*/\1/p' <<<"$block" | head -n 1)
  target=$(sed -n 's/^> \([A-Z]* [^ ]*\) HTTP.*/\1/p' <<<"$block" | head -n 1)
  took=$(sed -n 's/^\* Request took //p' <<<"$block" | head -n 1)
  status=$(sed -n 's/^< HTTP\/[0-9.]* \([0-9]*\).*/\1/p' <<<"$block" | head -n 1)
  request_id=$(sed -n 's/^< X-Github-Request-Id: //p' <<<"$block" | head -n 1)
  # The response body: the lines after the last response header, up to "* Request took".
  body=$(awk '/^< /{n=NR; delete b; next} n && /^\* Request took /{exit} n{b[NR]=$0} END{for(i=n+1;i<=NR;i++) if(i in b) print b[i]}' <<<"$block" \
    | tr -s ' \n\t' ' ' | sed 's/^ //; s/ $//' | cut -c 1-400)
  message=$(grep -v '^[*<>] \|^[*<>]$' "$debug" | grep '^gh: ' | tail -n 1)
  echo "::warning::GitHub API read failed, attempt $attempt of $GH_READ_ATTEMPTS: ${target:-no request line}; started ${started:-unknown}; took ${took:-unknown}; HTTP ${status:-no response}; X-GitHub-Request-Id ${request_id:-none}; ${message:-gh gave no message}; response: ${body:-none}" >&2
  printf '%s\n' "$status"
}
