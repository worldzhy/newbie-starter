#!/usr/bin/env bash
# Behaviour tests for the failure report (ADR-047, ADR-094 发现 3).
#
# The contract under test: one failure prints one report — the ERR trap also
# fires in the parent of a command substitution whose child already reported —
# and the Prisma recovery steps appear only when a postgres-migrate one-shot
# actually failed. Pure bash + jq: no docker, no compose, no network.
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

# Stubs: the report inspects compose and docker, never a real stack.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  inspect)
    case "${3:-}" in
      *Created*) echo "2026-12-19T00:00:00Z" ;;
      *State.Status*) echo "${STUB_PROBE:-exited none 1}" ;;
      *) echo "" ;;
    esac
    ;;
  logs) echo "stub log: $*" ;;
esac
exit 0
STUB
cat >"$TMP/bin/compose" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"config --format json"*)
    jq -cn --arg services "${STUB_SERVICES:-backend}" --arg oneshots "${STUB_ONESHOTS:-}" '
      ($services | split(" ") | map(select(length > 0))) as $all
      | ($oneshots | split(" ") | map(select(length > 0))) as $os
      | {services: ($all | map(. as $svc
          | {key: $svc, value: ({image: "stub"}
              + (if ($os | index($svc)) then {restart: "no"} else {} end))})
          | from_entries)}'
    ;;
  *"config --services"*) printf '%s\n' ${STUB_SERVICES:-backend} ;;
  *"ps -aq"*) printf 'cid-%s\n' "${3:-svc}" ;;
  *) echo "stub compose ps" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/compose"

# run_failure SERVICES ONESHOTS PROBE — fail inside a command substitution after
# installing the trap: the shape that reported twice before the marker.
run_failure() {
  cat >"$TMP/run.sh" <<'RUN'
set -eEuo pipefail
source "$LIB"
INSTALL_DIR="$TMP/install"
COMPOSE="$TMP/bin/compose"
install_failure_trap
compute() { false; }
PLAN="$(compute)"
RUN
  STUB_SERVICES="$1" STUB_ONESHOTS="$2" STUB_PROBE="$3" LIB="$LIB" TMP="$TMP" TMPDIR="$TMP" \
    PATH="$TMP/bin:$PATH" bash "$TMP/run.sh" 2>&1
}

# 1. One failure, one report — even though the trap fires in the subshell and
#    again in its parent.
OUT="$(run_failure "postgres-migrate backend" "postgres-migrate" "exited none 1")"
RC=$?
[ "$RC" -ne 0 ] && ok "a failed deploy exits non-zero" || bad "a failed deploy exits non-zero: rc=$RC"
reports="$(printf '%s\n' "$OUT" | grep -c '=== deploy failed' || true)"
[ "$reports" = "1" ] && ok "a failure inside a command substitution reports once" \
  || bad "a failure inside a command substitution reports once: $reports report(s)"

# 2. A failed postgres-migrate is the case the Prisma steps explain.
blocks="$(printf '%s\n' "$OUT" | grep -c -- '--- recovery ---' || true)"
[ "$blocks" = "1" ] && ok "a failed migration prints the recovery steps once" \
  || bad "a failed migration prints the recovery steps once: $blocks block(s)"
printf '%s\n' "$OUT" | grep -q 'prisma migrate resolve' \
  && ok "the recovery steps name the prisma rollback" \
  || bad "the recovery steps name the prisma rollback"

# 2b. A failed clickhouse-migrate gets its own steps, never Prisma's.
OUT="$(run_failure "clickhouse-migrate" "clickhouse-migrate" "exited none 1")"
printf '%s\n' "$OUT" | grep -q '_clickhouse_schema_migrations' \
  && ok "a failed clickhouse migration prints its own recovery steps" \
  || bad "a failed clickhouse migration prints its own recovery steps"
printf '%s\n' "$OUT" | grep -q 'prisma migrate resolve' \
  && bad "a failed clickhouse migration prints no Prisma steps" \
  || ok "a failed clickhouse migration prints no Prisma steps"

# 3. Any other failure prints no recovery steps: they would point at a migration
#    that never ran (approval refusal, a bundle that failed its digest check).
OUT="$(run_failure "backend" "" "running unhealthy 1")"
printf '%s\n' "$OUT" | grep -q -- '--- recovery ---' \
  && bad "a non-migration failure prints no recovery steps" \
  || ok "a non-migration failure prints no recovery steps"
printf '%s\n' "$OUT" | grep -q 'stub log' \
  && ok "a non-migration failure still prints the failing service's logs" \
  || bad "a non-migration failure still prints the failing service's logs"

# 4. A direct call without the trap still reports (the guard only suppresses a
#    repeat of the same run).
OUT="$(
  source "$LIB"
  INSTALL_DIR="$TMP/install"
  COMPOSE="$TMP/bin/compose"
  STUB_SERVICES="backend" STUB_PROBE="running healthy 0" PATH="$TMP/bin:$PATH" \
    report_deploy_failure 3 7 2>&1
)"
RC=$?
[ "$RC" = "3" ] && ok "a direct call keeps the original exit code" \
  || bad "a direct call keeps the original exit code: rc=$RC"
printf '%s\n' "$OUT" | grep -q '=== deploy failed' \
  && ok "a direct call still reports" || bad "a direct call still reports"

if [ "$failures" -eq 0 ]; then
  echo "all failure report tests passed"
else
  echo "$failures failure report test(s) failed" >&2
  exit 1
fi