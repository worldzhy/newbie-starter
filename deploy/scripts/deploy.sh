#!/usr/bin/env bash
# Converge the whole stack on the release recorded in deploy.config.json.
# This is the SSM Run Command target for the GitHub Actions deploy pipeline.
#
# Usage:
#   deploy.sh                    converge to the release in deploy.config.json
#   deploy.sh --plan             compute the release plan and write it, converge nothing
#   deploy.sh --apply <planId>   execute an approved plan (single use)
#
#   The no-argument form is deliberately the only publish verb (ADR-092 D1):
#   the scope comes from the difference between the recorded release and what is
#   running, and a per-service verb would be a second way to bypass that
#   convergence, guarded only by discipline.
#
#   `--plan` and `--apply` implement the release plan contract (ADR-094): the
#   plan is canonical JSON addressed by its own sha256, stored at
#   release-notes/<planId>.json, and `--apply` verifies that the file still
#   hashes to the id, has not expired, was never executed and still describes
#   the current host state before it changes anything. Both render `.env` from
#   the secret before computing, so the approved model is the one that runs.
#
# Image references are complete references held per service (ADR-080 write
# wing, ADR-092 D3): a release injects BACKEND_IMAGE_TAG, WEB_SCANNER_IMAGE_TAG,
# PENETRATION_RUNNER_IMAGE_TAG and FRONTEND_IMAGE_TAG carrying
# `<repo>@sha256:<digest>`. This script validates that shape, writes back only
# the keys it received, and renders the same references into .env. A shared
# IMAGE_TAG is not read at all. `--apply` ignores those injected values: the
# approved plan is the only source of the references it executes.
#
# The exit code is a readiness judgement, not just compose's (ADR-047): every
# service in the stack must be healthy/running (one-shots must exit 0), must
# carry no deployment plumbing key in its env (ADR-093 D4), and any failure
# prints its own diagnostics instead of a bare exit status.
set -eEuo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  cat >&2 <<'USAGE'
usage: deploy.sh [--plan | --apply <planId>]

  (no arguments)        converge the whole stack to deploy.config.json
  --plan                write release-notes/<planId>.json and print the planId
  --apply <planId>      execute an approved plan exactly once (ADR-094)
USAGE
  exit 2
}

MODE=deploy
PLAN_ID=""
case "${1:-}" in
  "")
    [ "$#" -eq 0 ] || usage
    ;;
  --plan)
    [ "$#" -eq 1 ] || usage
    MODE=plan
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
DEPLOY_CONFIG="$INSTALL_DIR/deploy.config.json"
ENV_CONFIG="$INSTALL_DIR/env.config.json"
require_config "$DEPLOY_CONFIG" "$DEPLOY_CONFIG_SCHEMA" region backendImageTag frontendImageTag ecrRepositoryPrefix appName
require_config "$ENV_CONFIG" "$ENV_CONFIG_SCHEMA" region secretId siteDomain acmeEmail
REGION="$(resolve_region "$DEPLOY_CONFIG")"
# Each service pins its own complete reference (ADR-080, ADR-092 D3). The
# resolved values are exported so every compose call below — including the
# child render-env.sh — sees the same release instead of the .env written by
# the previous one. `--apply` drops caller overrides first: the approved plan
# is the source of the references it executes (ADR-094 D2).
if [ "$MODE" = "apply" ]; then
  unset BACKEND_IMAGE_TAG WEB_SCANNER_IMAGE_TAG PENETRATION_RUNNER_IMAGE_TAG FRONTEND_IMAGE_TAG
fi
export_deploy_env "$DEPLOY_CONFIG"
REGISTRY="$ECR_REPOSITORY_PREFIX"
init_compose
install_failure_trap

# Serialize deploys against this install directory. Backend and frontend
# releases are independent commands that share one host, and each run pulls
# images, extracts deploy assets, re-renders .env/Caddyfile and writes the host
# config in place; two concurrent runs can interleave those writes. The lock is
# per install dir and the kernel releases it when the script exits, so a crashed
# run leaves no stale lock behind. `--plan` takes it too: it reads the same
# state a deploy writes.
if command -v flock >/dev/null 2>&1; then
  exec 9>"${INSTALL_DIR}/.deploy-lock"
  flock -w 900 9 || die "another deploy has held ${INSTALL_DIR}/.deploy-lock for 900s; refusing to run concurrently"
else
  echo "WARNING: flock not available; concurrent deploys are not serialized" >&2
fi

cd "$INSTALL_DIR"

aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

# render_env_and_reload_caddy — re-render .env and the Caddyfile after the
# deploy assets changed, then reload Caddy in place when the rendered file
# differs. compose `up -d` does not recreate caddy when only the bind-mounted
# Caddyfile changed, so a new domain or proxy rule would otherwise keep serving
# the old config until someone restarted the container by hand (R53-12).
render_env_and_reload_caddy() {
  local before
  before="$(caddyfile_hash)"
  "${INSTALL_DIR}/scripts/render-env.sh"
  if [ "$(caddyfile_hash)" != "$before" ] \
    && $COMPOSE ps --services --status running 2>/dev/null | grep -qx "caddy"; then
    if $COMPOSE exec -T caddy caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null; then
      $COMPOSE exec -T caddy caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
      echo "caddy reloaded with the re-rendered Caddyfile"
    else
      die "rendered Caddyfile failed validation; refusing to reload caddy (previous config keeps serving)"
    fi
  fi
}

caddyfile_hash() {
  sha256sum "${INSTALL_DIR}/Caddyfile" 2>/dev/null | cut -d' ' -f1 || true
}

# prepare_release_assets — refresh the deploy payload from the backend image
# and re-render the host files. The image is the single source of truth; the
# host never clones the repository.
prepare_release_assets() {
  $COMPOSE pull backend >/dev/null
  extract_deploy_assets "$BACKEND_IMAGE" "$INSTALL_DIR"
  render_env_and_reload_caddy
}

# converge PLAN PLAN_ID [APPROVAL_JSON] — run the whole-stack convergence and
# record plan/report in the shared event log. `planId` makes the record
# single-use for `--apply`; `approval` appears only when the environment
# required or received one (ADR-094 D3).
converge() {
  local plan="$1" plan_id="$2" approval="${3:-}" before after report
  echo "=== deploy plan ==="
  print_release_plan "$plan_id" "$plan"
  before="$(ps_snapshot)"
  $COMPOSE pull
  $COMPOSE up -d
  # Enumerate with -a: a service that was created and then died is exactly what
  # the gate must catch, and plain `ps --services` omits exited containers
  # (R37-01). This stack declares no profiles and no positional services any
  # more, so the list is the full set `up -d` just managed.
  mapfile -t deployed < <($COMPOSE ps -a --services)
  [ "${#deployed[@]}" -gt 0 ] || ready_fail "no services found after up -d; nothing to verify"
  wait_for_services_ready "${deployed[@]}"
  # Deployment plumbing is interpolation-only (ADR-093 D4): a container that
  # carries one of those keys read a file or an env list it should not.
  assert_no_plumbing_env "${deployed[@]}"

  # Report after the fact: what actually changed, by container identity and
  # image reference. A whole-stack convergence can replace containers another
  # repository's pipeline published, and that is precisely what this line makes
  # visible.
  after="$(ps_snapshot)"
  report="$(deploy_report_json "$before" "$after")"
  echo "=== deploy report ==="
  print_change_lines "$report"
  # One machine-readable line for the pipeline's chat notification: the planId
  # plus counts. The full plan above stays in the SSM output and the event log
  # (ADR-094 amendment B).
  echo "=== deploy summary ==="
  deploy_summary_json "$plan" "$plan_id" "$report"
  record_deploy_event "$plan" "$report" "$WROTE" "$plan_id" "$approval"
  echo "=== deploy end ==="
}

# --- --plan: compute and store the plan, converge nothing --------------------
if [ "$MODE" = "plan" ]; then
  # Migration facts come from the image payload, so the desired backend image
  # must be local. Pulling an image is not a deployment: no container, file or
  # config is touched.
  $COMPOSE pull backend >/dev/null
  # `.env` is the rendered cache of the secret, not a fact about the desired
  # state: render it first, so the plan hashes the model `--apply` will run
  # instead of the previous release's render (ADR-094 D5, 补记 C). This writes
  # one derived file and converges nothing.
  load_env_secret
  render_env_file "$ENV_SECRET_JSON" "${INSTALL_DIR}/.env"
  PLAN="$(compute_release_plan)"
  PLAN_ID="$(write_release_plan "$PLAN")"
  # Keep stdout machine-readable: the pipeline captures the planId, the summary
  # goes to the SSM log.
  print_release_plan "$PLAN_ID" "$PLAN" >&2
  echo "$PLAN_ID"
  exit 0
fi

# --- --apply: execute exactly the approved plan -----------------------------
PLAN=""
APPROVAL_JSON=""
if [ "$MODE" = "apply" ]; then
  PLAN_FILE="$(validate_release_plan "$PLAN_ID")"
  APPROVAL_JSON="$(release_plan_approval "$ENV_CONFIG")"

  # Pin the approved references with a last-wins compose override instead of
  # trusting the caller or the host config to still say the same thing.
  PLAN_OVERRIDE="${INSTALL_DIR}/.release-plan-${PLAN_ID}.yml"
  if write_plan_override "$PLAN_FILE" "$PLAN_OVERRIDE"; then
    init_compose "$PLAN_OVERRIDE"
  fi
  # Migration facts are read out of the image the approved plan deploys, not
  # out of the config the previous release wrote.
  BACKEND_IMAGE="$(desired_images | awk -F'\t' '$1 == "backend" { print $2; exit }')"
  [ -n "$BACKEND_IMAGE" ] || die "the compose model declares no backend image"
  export BACKEND_IMAGE

  # The drift check compares the approved body with a freshly computed one:
  # config edits, a manual `up`, an applied migration or a secret-key change
  # between approval and execution all surface here as a mismatch. `.env` is
  # re-rendered first for the same reason as `--plan`: the comparison must be
  # between the approved model and the one this run will execute (补记 C).
  $COMPOSE pull backend >/dev/null
  load_env_secret
  render_env_file "$ENV_SECRET_JSON" "${INSTALL_DIR}/.env"
  CURRENT_PLAN="$(compute_release_plan)"
  APPROVED_BODY="$(plan_body_of_file "$PLAN_FILE")"
  CURRENT_BODY="$(plan_body_of_text "$CURRENT_PLAN")"
  if [ "$APPROVED_BODY" != "$CURRENT_BODY" ]; then
    die "release plan $PLAN_ID no longer matches the current deploy state (changed: $(plan_changed_fields "$APPROVED_BODY" "$CURRENT_BODY")); run --plan again"
  fi

  # Record the release this run owns before anything reads the config again.
  WRITES="$(plan_image_writes "$PLAN_FILE")"
  WROTE="[]"
  if [ -n "$WRITES" ]; then
    mapfile -t write_args < <(printf '%s\n' "$WRITES" | cut -f1,2 | tr '\t' '\n')
    write_image_tags "$DEPLOY_CONFIG" "${write_args[@]}"
    WROTE="$(printf '%s\n' "$WRITES" | cut -f1 | jq -Rcs 'split("\n") | map(select(length > 0))')"
  fi
  export_deploy_env "$DEPLOY_CONFIG"
  prepare_release_assets
  PLAN="$(plan_canonical_of_file "$PLAN_FILE")"
else
  # --- no arguments: the recorded release is the desired state --------------
  # Record the references this run owns before .env is rendered from the same
  # config (ADR-080 write wing): the record on disk and the containers then
  # describe one release, and the next convergence reads it as its input.
  WRITES="$(pending_image_writes)"
  WROTE="[]"
  if [ -n "$WRITES" ]; then
    mapfile -t write_args < <(printf '%s\n' "$WRITES" | cut -f1,2 | tr '\t' '\n')
    write_image_tags "$DEPLOY_CONFIG" "${write_args[@]}"
    WROTE="$(printf '%s\n' "$WRITES" | cut -f1 | jq -Rcs 'split("\n") | map(select(length > 0))')"
  fi
  prepare_release_assets
  # Degraded facts are allowed here only: the no-argument form is also the
  # recovery path for a stopped stack, while --plan / --apply stay strict.
  PLAN="$(compute_release_plan true)"
  PLAN_ID="$(plan_id_of_text "$PLAN")"
fi

converge "$PLAN" "$PLAN_ID" "$APPROVAL_JSON"

if [ "$MODE" = "apply" ] && [ -n "${PLAN_OVERRIDE:-}" ]; then
  rm -f "$PLAN_OVERRIDE"
fi
docker image prune -f >/dev/null
echo "deploy.sh completed"