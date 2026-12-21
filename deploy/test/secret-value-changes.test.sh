#!/usr/bin/env bash
# Behaviour tests for the applied-vs-live secret comparison (ADR-098 D7).
#
# The contract under test: `secret_value_changes_json` names the keys whose value
# differs between what `--apply` rendered to the install root and what the
# environment secret carries now — and never a value. Both sides are rendered by
# `render_env_file`, so escaping must not make equal values look different, and a
# host with no applied env file answers `null` instead of "nothing changed".
# Pure bash + jq: no docker, no compose, no network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$SCRIPT_DIR/../scripts/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

source "$LIB"

# changes APPLIED_JSON LIVE_JSON — render both secrets the way `--apply` and
# `--observe` do, then compare the two files.
changes() {
  render_env_file "$1" "$TMP/.env" || return 1
  render_env_file "$2" "$TMP/live.env" || return 1
  secret_value_changes_json "$TMP/.env" "$TMP/live.env"
}

# field JSON NAME — one array out of the comparison as compact JSON.
field() { printf '%s' "$1" | jq -c ".$2"; }

# assert_keys NAME CHANGES FIELD EXPECTED — compare one array.
assert_keys() {
  local actual
  actual="$(field "$2" "$3")"
  if [ "$actual" = "$4" ]; then
    ok "$1"
  else
    bad "$1: expected $3=$4, got $actual"
  fi
}

# 1. Equal sets in a different order are not a change: the comparison is keyed,
#    not positional.
OUT="$(changes '{"B":"2","A":"1"}' '{"A":"1","B":"2"}')"
assert_keys "an equal secret in another order reports nothing changed" "$OUT" changed "[]"
assert_keys "an equal secret in another order adds no key" "$OUT" added "[]"
assert_keys "an equal secret in another order removes no key" "$OUT" removed "[]"

# 2. Values needing the renderer's escape are compared through it, so a newline,
#    an "=" or an empty value cannot read as a difference on its own.
TRICKY='{"MULTI":"line1\nline2","EQUALS":"a=b","EMPTY":"","QUOTED":"\"x\""}'
OUT="$(changes "$TRICKY" "$TRICKY")"
assert_keys "escaped values that match report nothing changed" "$OUT" changed "[]"
assert_keys "escaped values that match add no key" "$OUT" added "[]"
assert_keys "escaped values that match remove no key" "$OUT" removed "[]"

# 3. One key of each kind is named, and an untouched key is not.
OUT="$(changes '{"KEEP":"same","FLIP":"before","OLD":"x"}' '{"KEEP":"same","FLIP":"after","NEW":"y"}')"
assert_keys "a differing value is named as changed" "$OUT" changed '["FLIP"]'
assert_keys "a key only the live secret has is named as added" "$OUT" added '["NEW"]'
assert_keys "a key only the applied secret has is named as removed" "$OUT" removed '["OLD"]'

# 4. Only names ship: the values never appear in the comparison.
if printf '%s' "$OUT" | grep -q 'after'; then
  bad "the comparison leaks no live value"
else
  ok "the comparison leaks no live value"
fi
if printf '%s' "$OUT" | grep -q 'before'; then
  bad "the comparison leaks no applied value"
else
  ok "the comparison leaks no applied value"
fi

# 5. Several changed keys come out sorted, so the notification is stable.
OUT="$(changes '{"B":"1","A":"1","C":"1"}' '{"A":"2","B":"2","C":"2"}')"
assert_keys "changed keys are sorted" "$OUT" changed '["A","B","C"]'

# 6. A trailing newline is a different value: escaping alone must not hide it.
OUT="$(changes '{"K":"line"}' '{"K":"line\n"}')"
assert_keys "a value that gained a newline is changed" "$OUT" changed '["K"]'

# 7. A secret whose keys were all dropped is reported as removed, not as an
#    absent answer.
OUT="$(changes '{"A":"1","B":"2"}' '{}')"
assert_keys "dropping every key reports each as removed" "$OUT" removed '["A","B"]'
assert_keys "dropping every key adds nothing" "$OUT" added "[]"

# 8. No applied env file means no answer: `null`, never an empty change set.
render_env_file '{"A":"1"}' "$TMP/live.env"
OUT="$(secret_value_changes_json "$TMP/absent.env" "$TMP/live.env")"
if [ "$OUT" = "null" ]; then
  ok "a host with no applied env file answers null"
else
  bad "a host with no applied env file answers null: got $OUT"
fi

if [ "$failures" -eq 0 ]; then
  echo "all secret value change tests passed"
else
  echo "$failures secret value change test(s) failed" >&2
  exit 1
fi