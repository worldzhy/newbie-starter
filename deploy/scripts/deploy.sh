#!/usr/bin/env bash
# Pull the requested images from ECR and recreate the compose services.
# This is the SSM Run Command target for the GitHub Actions deploy pipeline.
#
# Usage: deploy.sh [service ...]
#   deploy.sh                 # pull + recreate the whole stack (runs migrations)
#   deploy.sh backend         # new backend image; postgres-migrate + module migrators run automatically
#   deploy.sh frontend        # deploy a new frontend image
#
# Image tags are per service (ADR-080): backend services resolve through
# backendImageTag / BACKEND_IMAGE_TAG and frontend through frontendImageTag /
# FRONTEND_IMAGE_TAG. A shared IMAGE_TAG is not read at all.
#
# The exit code is a readiness judgement, not just compose's (ADR-047): every
# recreated service must be healthy/running (one-shots must exit 0), and any
# failure prints its own diagnostics instead of a bare exit status.
set -eEuo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY_CONFIG="$INSTALL_DIR/deploy.config.json"
require_config "$DEPLOY_CONFIG" "$DEPLOY_CONFIG_SCHEMA" region backendImageTag frontendImageTag ecrRepositoryPrefix appName
REGION="$(resolve_region "$DEPLOY_CONFIG")"
# Each service pins its own tag (ADR-080). The resolved tags are exported so the
# child render-env.sh writes the same values into .env; otherwise compose would
# pull a different image than BACKEND_IMAGE below.
resolve_image_tags "$DEPLOY_CONFIG"
REGISTRY="$(json_val "$DEPLOY_CONFIG" ecrRepositoryPrefix)"
APP_NAME="$(json_val "$DEPLOY_CONFIG" appName)"
COMPOSE="docker compose -f ${INSTALL_DIR}/compose.framework.yml -f ${INSTALL_DIR}/compose.modules.yml -f ${INSTALL_DIR}/compose.application.yml"
install_failure_trap

# Serialize deploys against this install directory. Backend and frontend
# releases are independent commands that share one host, and each run pulls
# images, extracts deploy assets and re-renders .env/Caddyfile in place; two
# concurrent runs can interleave those writes. The lock is per install dir and
# the kernel releases it when the script exits, so a crashed run leaves no
# stale lock behind.
if command -v flock >/dev/null 2>&1; then
  exec 9>"${INSTALL_DIR}/.deploy-lock"
  flock -w 900 9 || die "another deploy has held ${INSTALL_DIR}/.deploy-lock for 900s; refusing to run concurrently"
else
  echo "WARNING: flock not available; concurrent deploys are not serialized" >&2
fi

cd "$INSTALL_DIR"

aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

BACKEND_IMAGE="${REGISTRY}/${APP_NAME}-backend:${BACKEND_IMAGE_TAG}"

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

if [ "$#" -eq 0 ]; then
  $COMPOSE pull
  $COMPOSE up -d
  # Enumerate with -a: a service that was created and then died is exactly what
  # the gate must catch, and plain `ps --services` omits exited containers
  # (R37-01). This stack declares no profiles, so the list is the full set
  # `up -d` just managed.
  mapfile -t deployed < <($COMPOSE ps -a --services)
  [ "${#deployed[@]}" -gt 0 ] || ready_fail "no services found after up -d; nothing to verify"
  wait_for_services_ready "${deployed[@]}"
else
  $COMPOSE pull "$@"

  # A backend release must always run every one-shot migration service
  # (postgres-migrate plus each module's <key>-migrate, discovered from the
  # merged compose model so this script stays module-agnostic, ADR-008 D1)
  # against the new image before the backend container is recreated. They
  # share the backend image, so no extra pull is needed.
  services=("$@")
  if printf '%s\n' "$@" | grep -qx "backend"; then
    while IFS= read -r one_shot; do
      if ! printf '%s\n' "${services[@]}" | grep -qx "$one_shot"; then
        services+=("$one_shot")
      fi
    done < <($COMPOSE config --services | grep -- '-migrate$' || true)

    # db-seed is not a migrator (it does not match the -migrate$ pattern) but
    # it must also run on every backend release so its idempotent seed
    # converges. Projects that do not declare the service are unaffected.
    if $COMPOSE config --services | grep -qx "db-seed"; then
      if ! printf '%s\n' "${services[@]}" | grep -qx "db-seed"; then
        services+=("db-seed")
      fi
    fi
  fi

  $COMPOSE up -d "${services[@]}"
  wait_for_services_ready "${services[@]}"
fi

docker image prune -f >/dev/null
echo "deploy.sh completed: $*"
