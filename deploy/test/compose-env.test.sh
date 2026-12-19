#!/usr/bin/env bash
# Behaviour tests for the compose env surface (ADR-093 D4/D5).
#
# The contract under test: one changed deployment reference, or one unrelated
# app key, must leave every other service's resolved compose model identical.
# That is what lets whole-stack convergence rebuild only the services that
# changed (ADR-092 D1). The assertion compares compose's own resolved model
# (`config --format json`), i.e. exactly what `up -d` diffs.
#
# Needs docker compose for the resolution step; skipped with a notice when the
# docker CLI is not available.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY="$SCRIPT_DIR/.."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

if ! docker compose version >/dev/null 2>&1; then
  echo "ok - compose model tests skipped (docker compose unavailable)"
  exit 0
fi

REG="123456789012.dkr.ecr.us-east-1.amazonaws.com"
DIGEST_A="sha256:$(printf '%064d' 0 | tr 0 a)"
DIGEST_B="sha256:$(printf '%064d' 0 | tr 0 b)"

cp "$DEPLOY/compose.framework.yml" "$DEPLOY/compose.datastores.yml" "$DEPLOY/compose.application.yml" "$TMP/"

# The app keys compose interpolates; `LLM_API_KEY` stands for any key only the
# backend reads.
write_env() {
  cat >"$TMP/.env" <<ENV
POSTGRES_USER=app
POSTGRES_PASSWORD=secret
POSTGRES_DB=app
PRISMA_DATABASE_URL=postgresql://app:secret@postgres:5432/app
LLM_API_KEY=$1
ENV
}

# Deployment plumbing, exported by the entry script from deploy.config.json
# (ADR-093 amendment A) — never written to a file.
export APP_NAME=demo
export ECR_REPOSITORY_PREFIX="$REG"
export AWS_REGION=us-east-1
export BACKEND_IMAGE="$REG/demo-backend@$DIGEST_A"
export FRONTEND_IMAGE="$REG/demo-frontend@$DIGEST_A"
export WEB_SCANNER_IMAGE="$REG/demo-web-scanner@$DIGEST_A"
export PENETRATION_RUNNER_IMAGE="$REG/demo-penetration-runner@$DIGEST_A"

model() {
  # `--profile ui`: the frontend is profile-gated, and a UI host (the case this
  # contract protects) resolves it into the model.
  docker compose --project-directory "$TMP" --profile ui \
    -f "$TMP/compose.framework.yml" -f "$TMP/compose.datastores.yml" -f "$TMP/compose.application.yml" \
    --env-file "$TMP/.env" config --format json 2>/dev/null
}

changed_services() { # BEFORE AFTER — services whose resolved config differs
  jq -r --slurpfile b "$1" '.services | to_entries[] | select(.value != $b[0].services[.key]) | .key' "$2"
}

write_env first
model >"$TMP/baseline.json"
if [ ! -s "$TMP/baseline.json" ] || ! jq -e '.services.postgres and .services.frontend and .services.backend' \
  "$TMP/baseline.json" >/dev/null 2>&1; then
  bad "the compose model resolves postgres, backend and frontend"
  echo "$failures compose env test(s) failed" >&2
  exit 1
fi

# 1. Moving one image reference changes that service and nothing else.
FRONTEND_IMAGE="$REG/demo-frontend@$DIGEST_B" model >"$TMP/reference.json"
changed="$(changed_services "$TMP/baseline.json" "$TMP/reference.json")"
[ "$changed" = "frontend" ] && ok "one reference change touches only its service" \
  || bad "one reference change touches only its service: changed=[$changed]"

# 2. An app key only the backend reads must not reach the datastores, the edge
#    or the UI — the contagion ADR-093 D4 removes.
write_env second
model >"$TMP/appkey.json"
changed="$(changed_services "$TMP/baseline.json" "$TMP/appkey.json")"
leaked=""
for svc in postgres postgres-migrate caddy frontend; do
  if printf '%s\n' "$changed" | grep -qx "$svc"; then leaked="$leaked $svc"; fi
done
if [ -n "$leaked" ]; then
  bad "a backend-only app key stays out of other services: leaked=$leaked"
elif printf '%s\n' "$changed" | grep -qx backend; then
  ok "a backend-only app key stays out of other services"
else
  bad "a backend-only app key stays out of other services: backend did not change (changed=[$changed])"
fi

if [ "$failures" -eq 0 ]; then
  echo "all compose env tests passed"
else
  echo "$failures compose env test(s) failed" >&2
  exit 1
fi