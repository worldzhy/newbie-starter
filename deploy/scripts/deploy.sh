#!/usr/bin/env bash
# Export this instance's actual state, and execute one approved release plan.
#
# Usage:
#   deploy.sh --observe         write the actual state as JSON to stdout, change nothing
#   deploy.sh --apply <planId>  execute the approved plan stored at plans/<planId>.json
#
# The instance has two verbs and no planner (devbie ADR-096 D11). Rendering and
# the difference between the declared and the actual stack are computed in CI:
# the release stages `compose.yml`, `Caddyfile`, `env.keys.json` and
# `plans/<planId>.json` at the install root, and this script only reads the
# state, executes the named plan and records the result in `deployed.json` and
# `events.jsonl`. There is deliberately no no-argument convergence: a release
# always names the plan it executes, so what was approved and what ran cannot be
# two different documents (ADR-096 D5/D6).
#
# `--apply` refuses four things before it touches a container (ADR-096 D6):
#
#   1. the plan expired;
#   2. the event log already records this planId (replay);
#   3. the current stack no longer matches what the plan was computed against —
#      the staged artifacts hash differently, a row the plan called `create`
#      already has a container, a row it called `recreate` already carries the
#      new definition, a row it said nothing about moved, or the pending
#      migrations differ;
#   4. the plan requires an approval the caller did not bring.
#
# A refusal writes no event and changes no container: a refusal is not a release.
#
# The exit code is a readiness judgement, not just compose's (ADR-047): every
# service in the stack must be healthy/running (one-shots must exit 0), and a
# failure prints its own diagnostics instead of a bare exit status.
set -eEuo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  cat >&2 <<'USAGE'
usage: deploy.sh --observe | --apply <planId>

  --observe         export the actual state as JSON and change nothing
  --apply <planId>  execute the approved plan at plans/<planId>.json, once
USAGE
  exit 2
}

MODE=""
PLAN_ID=""
case "${1:-}" in
  --observe)
    [ "$#" -eq 1 ] || usage
    MODE=observe
    ;;
  --apply)
    [ "$#" -eq 2 ] || usage
    MODE=apply
    PLAN_ID="$2"
    ;;
  *)
    usage
    ;;
esac

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_CONFIG="$INSTALL_DIR/env.config.json"
require_config "$ENV_CONFIG" "$ENV_CONFIG_SCHEMA" region secretId appName environment
ENVIRONMENT="$(json_val "$ENV_CONFIG" environment)"
case "$ENVIRONMENT" in
  staging | production) ;;
  *)
    die "env.config.json:environment must be staging or production; got: $ENVIRONMENT (dev never deploys, ADR-096 D2)"
    ;;
esac
APP_NAME="$(json_val "$ENV_CONFIG" appName)"
export APP_NAME
AWS_REGION="$(resolve_region "$ENV_CONFIG")"
export AWS_REGION

install_failure_trap

# The rendered model is the only description of the stack on this host
# (ADR-096 D1): every verb reads it, so a missing artifact is a staging failure
# rather than something to assemble here.
[ -f "${INSTALL_DIR}/compose.yml" ] \
  || die "no compose.yml at $INSTALL_DIR; the release stages the rendered artifacts before any deploy verb runs"

# Serialize against this install directory: two releases may overlap on one
# host, and both would render the env file and write the actual-state record in
# place. The kernel releases the lock when the script exits, so a crashed run
# leaves no stale lock; `--observe` takes it too, because it reads the same
# state an apply writes.
if command -v flock >/dev/null 2>&1; then
  exec 9>"${INSTALL_DIR}/.deploy-lock"
  flock -w 900 9 || die "another deploy has held ${INSTALL_DIR}/.deploy-lock for 900s; refusing to run concurrently"
else
  echo "WARNING: flock not available; concurrent deploys are not serialized" >&2
fi

# --- --observe: export the actual state, change nothing ----------------------
if [ "$MODE" = "observe" ]; then
  # Interpolation values come from the secret, and the rendered env file is a
  # cache rather than a fact (ADR-094 补记 C). This run writes that cache to a
  # temporary file and deletes it on exit, so observing a host never touches the
  # install root.
  OBSERVE_ENV_FILE="$(mktemp "${TMPDIR:-/tmp}/observe-env.XXXXXX")"
  trap 'rm -f "$OBSERVE_ENV_FILE"' EXIT
  init_compose "$OBSERVE_ENV_FILE"
  load_env_secret
  render_env_file "$ENV_SECRET_JSON" "$OBSERVE_ENV_FILE"
  BACKEND_IMAGE="$(backend_image)"
  export BACKEND_IMAGE
  [ -n "$BACKEND_IMAGE" ] \
    || die "compose.yml declares no backend image; the migration facts cannot be read (ADR-094 D5)"
  # Pulling is not a change to the stack: no container, file or config is
  # touched, and without the image the plan would be built on a guess. Progress
  # goes to stderr because stdout is the JSON document CI parses.
  ecr_login
  $COMPOSE pull backend >&2
  observed_state_json
  exit 0
fi

# --- --apply: execute exactly the approved plan ------------------------------
PLAN_FILE="$(validate_release_plan "$PLAN_ID")"
APPROVAL_JSON="$(release_plan_approval "$PLAN_FILE")"

# The approved artifacts are the executed artifacts (ADR-096 D5): the plan's
# artifact digests were computed from the rendered files in CI, so a different
# set on disk means the approval no longer describes what would run.
ARTIFACT_CHANGED="$(artifact_drift "$PLAN_FILE")"
[ -z "$ARTIFACT_CHANGED" ] \
  || die "the staged artifacts differ from the approved plan:$ARTIFACT_CHANGED; stage the release package again"

# `.env` is the rendered cache of the secret (ADR-094 补记 C): compose
# interpolates the model's `${KEY}` placeholders from it, and backup.sh reads the
# values it does not hold itself. It is written only after every refusal that
# does not need the stack, so a refused apply leaves the install root untouched.
init_compose
load_env_secret
render_env_file "$ENV_SECRET_JSON" "${INSTALL_DIR}/.env"

# Migration facts are read out of the image the approved plan deploys, not out
# of whatever the previous release left behind (ADR-094 D5).
BACKEND_IMAGE="$(backend_image)"
export BACKEND_IMAGE
[ -n "$BACKEND_IMAGE" ] || die "compose.yml declares no backend image; the migration facts cannot be read"
ecr_login
$COMPOSE pull backend >/dev/null

FACTS="$(stack_facts_json)"
POSTGRES_PENDING="$(postgres_pending_migrations_json)"
CLICKHOUSE_PENDING="$(clickhouse_pending_migrations_json)"
MIGRATIONS="$(jq -cn --argjson postgres "$POSTGRES_PENDING" --argjson clickhouse "$CLICKHOUSE_PENDING" \
  '{postgres: $postgres, clickhouse: $clickhouse}')"

PLAN_JSON="$(jq -S -c . "$PLAN_FILE")"
CHANGED="$(drift_fields "$PLAN_JSON" "$FACTS" "$MIGRATIONS")"
[ -z "$CHANGED" ] \
  || die "plan $PLAN_ID no longer matches this instance (changed: $CHANGED); plan and approve the release again"

PREVIOUS_ARTIFACTS=""
if [ -f "${INSTALL_DIR}/${DEPLOYED_FILE}" ]; then
  PREVIOUS_ARTIFACTS="$(jq -r '.artifacts // ""' "${INSTALL_DIR}/${DEPLOYED_FILE}" 2>/dev/null || true)"
fi

echo "=== deploy plan ==="
print_release_plan "$PLAN_JSON"

BEFORE="$(ps_snapshot)"
$COMPOSE pull
# `--remove-orphans` is how a row the declaration dropped leaves the host: the
# plan carries that row as `remove`, and the drift check above has already
# confirmed no unplanned orphan exists.
$COMPOSE up -d --remove-orphans
# Enumerate with -a: a one-shot that has already exited is exactly what the
# readiness gate must inspect.
mapfile -t DEPLOYED_SERVICES < <($COMPOSE ps -a --services)
[ "${#DEPLOYED_SERVICES[@]}" -gt 0 ] || ready_fail "no services found after up -d; nothing to verify"
wait_for_services_ready "${DEPLOYED_SERVICES[@]}"

AFTER="$(ps_snapshot)"
REPORT="$(deploy_report_json "$BEFORE" "$AFTER")"
echo "=== deploy report ==="
print_change_lines "$REPORT"

# The record of what runs now, written only here (ADR-096 D4). It is rewritten
# before the event so a reader that walks both files sees the newer state with
# the event that produced it.
write_deployed_state "$PLAN_FILE"

# The Caddyfile is bind-mounted, so compose does not recreate caddy when only
# that file changed; a new domain or proxy rule would otherwise keep serving the
# old config until someone restarted the container by hand (R53-12). The
# artifacts digest is the record of which rendered set caddy is serving.
CURRENT_ARTIFACTS="$(jq -r '.artifacts.digest' "$PLAN_FILE")"
if [ "$PREVIOUS_ARTIFACTS" != "$CURRENT_ARTIFACTS" ] && service_running caddy; then
  if $COMPOSE exec -T caddy caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null; then
    $COMPOSE exec -T caddy caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
    echo "caddy reloaded with the approved Caddyfile"
  else
    ready_fail "the approved Caddyfile failed validation; refusing to reload caddy (the previous config keeps serving)"
  fi
fi

# One machine-readable line for the pipeline's chat notification: the planId
# plus counts. The full plan above stays in the SSM output and the event log
# (ADR-094 amendment B).
echo "=== deploy summary ==="
deploy_summary_json "$PLAN_JSON" "$PLAN_ID" "$REPORT"
record_deploy_event "$PLAN_JSON" "$REPORT" "$APPROVAL_JSON" "$PLAN_ID"
echo "=== deploy end ==="

docker image prune -f >/dev/null
echo "deploy.sh completed"