#!/usr/bin/env bash
# Converge the whole stack on the release recorded in deploy.config.json.
# This is the SSM Run Command target for the GitHub Actions deploy pipeline.
#
# Usage: deploy.sh
#   No arguments, deliberately (ADR-092 D1): the only release verb is a
#   whole-stack `up -d`, and scope comes from the difference between the
#   recorded release and what is running. A per-service verb would be a second
#   way to bypass that convergence, guarded only by discipline.
#
# Image references are complete references held per service (ADR-080 write
# wing, ADR-092 D3): a release injects BACKEND_IMAGE_TAG, WEB_SCANNER_IMAGE_TAG,
# PENETRATION_RUNNER_IMAGE_TAG and FRONTEND_IMAGE_TAG carrying
# `<repo>@sha256:<digest>`. This script validates that shape, writes back only
# the keys it received, and renders the same references into .env. A shared
# IMAGE_TAG is not read at all.
#
# The exit code is a readiness judgement, not just compose's (ADR-047): every
# service in the stack must be healthy/running (one-shots must exit 0), must
# carry no deployment plumbing key in its env (ADR-093 D4), and any failure
# prints its own diagnostics instead of a bare exit status.
set -eEuo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "$#" -gt 0 ]; then
  echo "ERROR: deploy.sh takes no arguments (ADR-092: whole-stack convergence only); got: $*" >&2
  exit 2
fi

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY_CONFIG="$INSTALL_DIR/deploy.config.json"
require_config "$DEPLOY_CONFIG" "$DEPLOY_CONFIG_SCHEMA" region backendImageTag frontendImageTag ecrRepositoryPrefix appName
REGION="$(resolve_region "$DEPLOY_CONFIG")"
# Each service pins its own complete reference (ADR-080, ADR-092 D3). The
# resolved values are exported so every compose call below — including the
# child render-env.sh — sees the same release instead of the .env written by
# the previous one.
export_deploy_env "$DEPLOY_CONFIG"
REGISTRY="$ECR_REPOSITORY_PREFIX"
init_compose
install_failure_trap

# Serialize deploys against this install directory. Backend and frontend
# releases are independent commands that share one host, and each run pulls
# images, extracts deploy assets, re-renders .env/Caddyfile and writes the host
# config in place; two concurrent runs can interleave those writes. The lock is
# per install dir and the kernel releases it when the script exits, so a crashed
# run leaves no stale lock behind.
if command -v flock >/dev/null 2>&1; then
  exec 9>"${INSTALL_DIR}/.deploy-lock"
  flock -w 900 9 || die "another deploy has held ${INSTALL_DIR}/.deploy-lock for 900s; refusing to run concurrently"
else
  echo "WARNING: flock not available; concurrent deploys are not serialized" >&2
fi

cd "$INSTALL_DIR"

aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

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

# Extract deploy/ assets (compose layers, Caddy template, scripts) from the
# backend image before recreating anything. The image is the single source
# of truth; the host never clones the repository.
$COMPOSE pull backend >/dev/null
extract_deploy_assets "$BACKEND_IMAGE" "$INSTALL_DIR"

# Re-render in case the new image changed the Caddy template.
#
# compose `up -d` does not recreate caddy when only the bind-mounted Caddyfile
# changed, so a new domain or proxy rule would silently keep serving the old
# config until someone restarted the container by hand (R53-12). Reload it in
# place instead — and only when the rendered file actually changed.
caddyfile_hash() {
  sha256sum "${INSTALL_DIR}/Caddyfile" 2>/dev/null | cut -d' ' -f1 || true
}
CADDYFILE_BEFORE="$(caddyfile_hash)"
"${INSTALL_DIR}/scripts/render-env.sh"
if [ "$(caddyfile_hash)" != "$CADDYFILE_BEFORE" ] \
  && $COMPOSE ps --services --status running 2>/dev/null | grep -qx "caddy"; then
  if $COMPOSE exec -T caddy caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null; then
    $COMPOSE exec -T caddy caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
    echo "caddy reloaded with the re-rendered Caddyfile"
  else
    die "rendered Caddyfile failed validation; refusing to reload caddy (previous config keeps serving)"
  fi
fi

# Plan before touching anything (ADR-092 D2): compose's own dry-run is the
# statement of what this release will change, and it goes to both the SSM
# output and the shared event log below.
BEFORE_SNAPSHOT="$(ps_snapshot)"
PLAN="$(deploy_plan_json "$BEFORE_SNAPSHOT")"
echo "=== deploy plan ==="
print_change_lines "$PLAN"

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

# Report after the fact: what actually changed, by container identity and image
# reference. A whole-stack convergence can replace containers another
# repository's pipeline published, and that is precisely what this line makes
# visible.
AFTER_SNAPSHOT="$(ps_snapshot)"
REPORT="$(deploy_report_json "$BEFORE_SNAPSHOT" "$AFTER_SNAPSHOT")"
echo "=== deploy report ==="
print_change_lines "$REPORT"
record_deploy_event "$PLAN" "$REPORT" "$WROTE"
echo "=== deploy end ==="

docker image prune -f >/dev/null
echo "deploy.sh completed"