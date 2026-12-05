#!/usr/bin/env bash
# Behaviour tests for per-service image tag resolution (ADR-080).
#
# The contract under test: backend services resolve only through
# backendImageTag / BACKEND_IMAGE_TAG and frontend only through
# frontendImageTag / FRONTEND_IMAGE_TAG. There is no shared tag and no fallback
# to the other service's value, so a missing key must fail instead of deploying
# a plausible-looking but wrong image.
#
# Pure bash + jq: no docker, no AWS, no network.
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

write_config() {
  cat > "$TMP/deploy.config.json" <<'JSON'
{
  "region": "us-east-1",
  "backendImageTag": "backend-sha",
  "frontendImageTag": "frontend-sha",
  "ecrRepositoryPrefix": "123456789012.dkr.ecr.us-east-1.amazonaws.com",
  "appName": "demo"
}
JSON
}

# 1. Each service resolves through its own key.
write_config
result="$(
  source "$LIB"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s' "$BACKEND_IMAGE_TAG" "$FRONTEND_IMAGE_TAG"
)"
[ "$result" = "backend-sha|frontend-sha" ] && ok "per-service keys" || bad "per-service keys: $result"

# 2. A backend override does not leak into the frontend tag.
result="$(
  source "$LIB"
  BACKEND_IMAGE_TAG="override-backend"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s' "$BACKEND_IMAGE_TAG" "$FRONTEND_IMAGE_TAG"
)"
[ "$result" = "override-backend|frontend-sha" ] && ok "backend override isolated" || bad "backend override isolated: $result"

# 3. A frontend override does not leak into the backend tag.
result="$(
  source "$LIB"
  FRONTEND_IMAGE_TAG="override-frontend"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s' "$BACKEND_IMAGE_TAG" "$FRONTEND_IMAGE_TAG"
)"
[ "$result" = "backend-sha|override-frontend" ] && ok "frontend override isolated" || bad "frontend override isolated: $result"

# 4. A missing key fails instead of falling back to the other service.
cat > "$TMP/missing.json" <<'JSON'
{
  "region": "us-east-1",
  "backendImageTag": "backend-sha",
  "ecrRepositoryPrefix": "123456789012.dkr.ecr.us-east-1.amazonaws.com",
  "appName": "demo"
}
JSON
if (source "$LIB" && resolve_image_tags "$TMP/missing.json") >/dev/null 2>&1; then
  bad "missing frontendImageTag must fail"
else
  ok "missing frontendImageTag fails"
fi

# 5. The retired shared IMAGE_TAG is ignored even when the caller still exports it.
result="$(
  source "$LIB"
  IMAGE_TAG="shared-legacy"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s' "$BACKEND_IMAGE_TAG" "$FRONTEND_IMAGE_TAG"
)"
[ "$result" = "backend-sha|frontend-sha" ] && ok "shared IMAGE_TAG ignored" || bad "shared IMAGE_TAG ignored: $result"

# 6. An empty override falls back to the configured value, not to an empty tag.
result="$(
  source "$LIB"
  BACKEND_IMAGE_TAG=""
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s' "$BACKEND_IMAGE_TAG"
)"
[ "$result" = "backend-sha" ] && ok "empty override falls back to config" || bad "empty override falls back to config: $result"

if [ "$failures" -eq 0 ]; then
  echo "all image tag tests passed"
else
  echo "$failures image tag test(s) failed" >&2
  exit 1
fi
