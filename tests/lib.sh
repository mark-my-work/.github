# shellcheck shell=bash
# Shared by every tests/*.test.sh. Source it; call `finish` last.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILS=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$3], got [$2]"; fi; }
assert_contains() { if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1: [$3] not in output:"; printf '%s\n' "$2" | sed 's/^/     | /'; fi; }
assert_absent() { if grep -qF -- "$3" <<<"$2"; then fail "$1: [$3] unexpectedly present"; else pass "$1"; fi; }
# A fake `gh` on PATH. It logs each call to $STUB_DIR/calls.log and replies from
# $STUB_DIR/rules.tsv: <glob over the joined args> TAB <exit status> TAB <response file>.
# The first matching rule wins; --jq is applied to the response as real gh would.
stub_gh() {
  STUB_DIR=$(mktemp -d); export STUB_DIR
  : > "$STUB_DIR/calls.log"; : > "$STUB_DIR/rules.tsv"
  PATH="$ROOT/tests/stub:$PATH"; export PATH
}
reply() { # reply <glob> <status> <body> [<stderr>]
  local f; f=$(mktemp -p "$STUB_DIR" resp.XXXX)
  printf '%s' "$3" > "$f"
  [ $# -lt 4 ] || printf '%s\n' "$4" > "$f.err"
  printf '%s\t%s\t%s\n' "$1" "$2" "$(basename "$f")" >> "$STUB_DIR/rules.tsv"
}
# Like reply, but the rule is checked before every rule already added, so a test can
# override a rule a shared setup function added.
reply_first() {
  reply "$@"
  { tail -n 1 "$STUB_DIR/rules.tsv"; sed '$d' "$STUB_DIR/rules.tsv"; } > "$STUB_DIR/rules.new"
  mv "$STUB_DIR/rules.new" "$STUB_DIR/rules.tsv"
}
# Like reply_first, but the rule answers one call only, so a test can make a call fail and
# then succeed.
reply_once() {
  reply_first "$@"
  sed -i '1s/$/\tonce/' "$STUB_DIR/rules.tsv"
}
# gh_read in scripts/gh-read.sh waits between attempts; the tests do not.
export GH_READ_PAUSE_SECONDS=0
# What gh writes to stderr, with GH_DEBUG=api, for a request GitHub ended with HTTP 504.
# shellcheck disable=SC2034  # used by the tests that source this file
GATEWAY_TIMEOUT=$(printf '%s\n' '* Request at 2026-12-07 00:26:27.1 +0000 UTC m=+0.1' '> POST /graphql HTTP/1.1' '' \
  '< HTTP/2.0 504 Gateway Timeout' '< X-Github-Request-Id: AB12:CD34' '' '{"message":"timeout"}' '' '* Request took 10.2s' 'gh: HTTP 504')
calls() { cat "$STUB_DIR/calls.log"; }
finish() { if [ "$FAILS" -eq 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi; }
# The request body of the Nth gh call (1-based), for calls made with --input -.
input_of() { cat "$STUB_DIR/input.$1"; }
