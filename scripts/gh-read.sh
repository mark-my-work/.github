# shellcheck shell=bash
# Sourced by the scripts that read through GitHub's API: gh_read <gh arguments> runs one read
# and prints what gh prints on stdout, and returns gh's exit status.
#
# When the read fails, gh_read writes a workflow warning to stderr that states, for the request
# that failed: when it started, how long it took, its HTTP status, its X-GitHub-Request-Id,
# which GitHub Support can use to find the request, and the start of the response body.
# gh's own error message says only "HTTP 504", which shows neither whether GitHub ended a slow
# request nor which request it was (mark-my-work/mmw#1367).
#
# gh_read never runs a read again: each failure still fails the run, so that the failures, and
# the details above, are there to find the cause of the 502 and 504 responses from.

gh_read() {
  local debug out rc
  debug=$(mktemp)
  # GH_DEBUG=api makes gh write each request and response to stderr, the token included: the
  # file is readable by its owner alone, and only the response's lines are printed.
  out=$(GH_DEBUG=api gh "$@" 2>"$debug"); rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$out"
  else
    gh_read_report "$debug"
  fi
  rm -f "$debug"
  return "$rc"
}

# gh_read_report <debug file>: writes the warning for the last request in the debug file to
# stderr. The debug file holds the requests of one read, one for each page of a paginated read,
# so the last request's page is the number of requests in it.
gh_read_report() {
  local debug=$1 text page block started target took status request_id body message
  # GitHub's HTML error pages end their lines with \r\n, and the workflow log starts a new line
  # at each \r: left in, a \r ends the warning in the middle of the response body.
  text=$(tr -d '\r' <"$debug")
  page=$(grep -c '^\* Request at ' <<<"$text")
  # The last request's lines: from its "* Request at" line to the end of the file.
  block=$(awk '/^\* Request at /{n=NR} {line[NR]=$0} END{for(i=n;i<=NR;i++) if(n) print line[i]}' <<<"$text")
  started=$(sed -n 's/^\* Request at \([0-9-]* [0-9:.]* [-+][0-9]*\).*/\1/p' <<<"$block" | head -n 1)
  target=$(sed -n 's/^> \([A-Z]* [^ ]*\) HTTP.*/\1/p' <<<"$block" | head -n 1)
  took=$(sed -n 's/^\* Request took //p' <<<"$block" | head -n 1)
  status=$(sed -n 's/^< HTTP\/[0-9.]* \([0-9]*\).*/\1/p' <<<"$block" | head -n 1)
  request_id=$(sed -n 's/^< X-Github-Request-Id: //p' <<<"$block" | head -n 1)
  # The response body: the lines after the last response header, up to "* Request took".
  body=$(awk '/^< /{n=NR; delete b; next} n && /^\* Request took /{exit} n{b[NR]=$0} END{for(i=n+1;i<=NR;i++) if(i in b) print b[i]}' <<<"$block" \
    | tr -s ' \n\t' ' ' | sed 's/^ //; s/ $//')
  # An HTML error page starts with a comment, a style sheet and markup: keep only its text.
  if [[ $body == '<'* ]]; then
    body=$(sed -E 's/<!--([^-]|-[^-])*-->//g; s/<(style|script)[^>]*>[^<]*<\/(style|script)>//g; s/<[^>]*>/ /g; s/ +/ /g; s/^ //; s/ $//' <<<"$body")
  fi
  body=$(cut -c 1-400 <<<"$body")
  message=$(grep -v '^[*<>] \|^[*<>]$' <<<"$text" | grep '^gh: ' | tail -n 1)
  echo "::warning::GitHub API read failed: ${target:-no request line}, page $page; started ${started:-unknown}; took ${took:-unknown}; HTTP ${status:-no response}; X-GitHub-Request-Id ${request_id:-none}; ${message:-gh gave no message}; response: ${body:-none}" >&2
}
