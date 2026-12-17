#!/usr/bin/env bash
# Behaviour tests for per-service image references (ADR-080, ADR-092 D3).
#
# The contract under test: each service resolves only through its own key, an
# injected <SERVICE>_IMAGE_TAG must be a digest reference, and deploy.sh's
# write-back records exactly the keys the running release owns.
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

REG="123456789012.dkr.ecr.us-east-1.amazonaws.com"
DIGEST_A="sha256:$(printf '%064d' 0 | tr 0 a)"
DIGEST_B="sha256:$(printf '%064d' 0 | tr 0 b)"

write_config() {
  cat > "$TMP/deploy.config.json" <<JSON
{
  "region": "us-east-1",
  "backendImageTag": "$REG/demo-backend@$DIGEST_A",
  "webScannerImageTag": "$REG/demo-web-scanner@$DIGEST_A",
  "penetrationRunnerImageTag": "$REG/demo-penetration-runner@$DIGEST_A",
  "frontendImageTag": "$REG/demo-frontend@$DIGEST_B",
  "ecrRepositoryPrefix": "$REG",
  "appName": "demo"
}
JSON
}

# 1. Each service resolves through its own key, verbatim.
write_config
result="$(
  source "$LIB"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s|%s|%s' "$BACKEND_IMAGE" "$WEB_SCANNER_IMAGE" "$PENETRATION_RUNNER_IMAGE" "$FRONTEND_IMAGE"
)"
expected="$REG/demo-backend@$DIGEST_A|$REG/demo-web-scanner@$DIGEST_A|$REG/demo-penetration-runner@$DIGEST_A|$REG/demo-frontend@$DIGEST_B"
[ "$result" = "$expected" ] && ok "per-service references" || bad "per-service references: $result"

# 2. A backend override does not leak into the other services.
result="$(
  source "$LIB"
  BACKEND_IMAGE_TAG="$REG/demo-backend@$DIGEST_B"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s' "$BACKEND_IMAGE" "$FRONTEND_IMAGE"
)"
[ "$result" = "$REG/demo-backend@$DIGEST_B|$REG/demo-frontend@$DIGEST_B" ] \
  && ok "backend override isolated" || bad "backend override isolated: $result"

# 3. A frontend override does not leak into the backend side.
result="$(
  source "$LIB"
  FRONTEND_IMAGE_TAG="$REG/demo-frontend@$DIGEST_A"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s|%s' "$BACKEND_IMAGE" "$FRONTEND_IMAGE"
)"
[ "$result" = "$REG/demo-backend@$DIGEST_A|$REG/demo-frontend@$DIGEST_A" ] \
  && ok "frontend override isolated" || bad "frontend override isolated: $result"

# 4. A missing required key fails instead of falling back to another service.
cat > "$TMP/missing.json" <<JSON
{
  "region": "us-east-1",
  "backendImageTag": "$REG/demo-backend@$DIGEST_A",
  "ecrRepositoryPrefix": "$REG",
  "appName": "demo"
}
JSON
if (source "$LIB" && resolve_image_tags "$TMP/missing.json") >/dev/null 2>&1; then
  bad "missing frontendImageTag must fail"
else
  ok "missing frontendImageTag fails"
fi

# 5. A host that declares no sidecar service may leave those keys unset.
cat > "$TMP/nosidecar.json" <<JSON
{
  "region": "us-east-1",
  "backendImageTag": "$REG/demo-backend@$DIGEST_A",
  "frontendImageTag": "$REG/demo-frontend@$DIGEST_B",
  "ecrRepositoryPrefix": "$REG",
  "appName": "demo"
}
JSON
result="$(
  source "$LIB"
  resolve_image_tags "$TMP/nosidecar.json"
  printf '%s|%s' "$WEB_SCANNER_IMAGE" "$PENETRATION_RUNNER_IMAGE"
)"
[ "$result" = "|" ] && ok "sidecar keys are optional" || bad "sidecar keys are optional: $result"

# 6. The retired shared IMAGE_TAG is ignored even when the caller still exports it.
result="$(
  source "$LIB"
  IMAGE_TAG="$REG/demo-backend@$DIGEST_B"
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s' "$BACKEND_IMAGE"
)"
[ "$result" = "$REG/demo-backend@$DIGEST_A" ] && ok "shared IMAGE_TAG ignored" || bad "shared IMAGE_TAG ignored: $result"

# 7. An empty override falls back to the configured value, not to an empty one.
result="$(
  source "$LIB"
  BACKEND_IMAGE_TAG=""
  resolve_image_tags "$TMP/deploy.config.json"
  printf '%s' "$BACKEND_IMAGE"
)"
[ "$result" = "$REG/demo-backend@$DIGEST_A" ] && ok "empty override falls back to config" \
  || bad "empty override falls back to config: $result"

# 8. A release that injects a mutable tag fails closed instead of deploying it.
if (source "$LIB" && BACKEND_IMAGE_TAG="$REG/demo-backend:prod" && resolve_image_tags "$TMP/deploy.config.json") \
  >/dev/null 2>&1; then
  bad "tag-shaped override must fail"
else
  ok "tag-shaped override fails"
fi

# 9. A config value that is still a tag (freshly seeded host) warns and resolves.
cat > "$TMP/seeded.json" <<JSON
{
  "region": "us-east-1",
  "backendImageTag": "$REG/demo-backend:staging",
  "frontendImageTag": "$REG/demo-frontend:staging",
  "ecrRepositoryPrefix": "$REG",
  "appName": "demo"
}
JSON
stderr="$(
  source "$LIB"
  resolve_image_tags "$TMP/seeded.json" 2>&1 >/dev/null
)"
result="$(
  source "$LIB"
  resolve_image_tags "$TMP/seeded.json" 2>/dev/null
  printf '%s' "$BACKEND_IMAGE"
)"
case "$stderr" in
  *WARNING*backendImageTag*) warned=1 ;;
  *) warned=0 ;;
esac
if [ "$warned" = "1" ] && [ "$result" = "$REG/demo-backend:staging" ]; then
  ok "tag-shaped config value warns and resolves"
else
  bad "tag-shaped config value warns and resolves: warn=$warned value=$result"
fi

# 10. Write-back touches only the keys the release owns.
write_config
cp "$TMP/deploy.config.json" "$TMP/before.json"
(
  source "$LIB"
  write_image_tags "$TMP/deploy.config.json" backendImageTag "$REG/demo-backend@$DIGEST_B"
) >/dev/null
result="$(jq -S '{backend: .backendImageTag, scanner: .webScannerImageTag, runner: .penetrationRunnerImageTag, frontend: .frontendImageTag} | map_values(. // "")' "$TMP/deploy.config.json")"
expected="$(
  jq -n --arg b "$REG/demo-backend@$DIGEST_B" --arg s "$REG/demo-web-scanner@$DIGEST_A" \
    --arg r "$REG/demo-penetration-runner@$DIGEST_A" --arg f "$REG/demo-frontend@$DIGEST_B" \
    '{backend: $b, scanner: $s, runner: $r, frontend: $f}' | jq -S .
)"
[ "$result" = "$expected" ] && ok "write-back scoped to its own key" || bad "write-back scoped to its own key: $result"

# 11. Keys outside the write set stay byte-identical.
[ "$(jq -r '.appName, .region, .ecrRepositoryPrefix' "$TMP/deploy.config.json")" = \
  "$(jq -r '.appName, .region, .ecrRepositoryPrefix' "$TMP/before.json")" ] \
  && ok "write-back preserves untouched keys" || bad "write-back preserves untouched keys"

# 12. Write-back is atomic: no temporary file survives a successful rewrite.
case "$(ls -1 "$TMP" | grep -c 'deploy.config.json\.')" in
  0) ok "write-back leaves no temporary file" ;;
  *) bad "write-back leaves no temporary file" ;;
esac

# 13. A failed write leaves the config byte-identical (no half-written file).
# Root bypasses directory permissions, so the failure cannot be staged there.
write_config
cp "$TMP/deploy.config.json" "$TMP/guard.json"
if [ "$(id -u)" = "0" ]; then
  ok "failed write leaves the config untouched (skipped: root bypasses permissions)"
else
  mkdir -p "$TMP/readonly"
  cp "$TMP/deploy.config.json" "$TMP/readonly/deploy.config.json"
  chmod 500 "$TMP/readonly"
  (
    source "$LIB"
    write_image_tags "$TMP/readonly/deploy.config.json" backendImageTag "$REG/demo-backend@$DIGEST_B"
  ) >/dev/null 2>&1
  status=$?
  chmod 700 "$TMP/readonly"
  if [ "$status" -eq 0 ]; then
    bad "write into a read-only directory must fail"
  elif cmp -s "$TMP/guard.json" "$TMP/readonly/deploy.config.json"; then
    ok "failed write leaves the config untouched"
  else
    bad "failed write leaves the config untouched"
  fi
fi

# 14. Write-back prints the old and the new reference.
write_config
output="$(
  source "$LIB"
  write_image_tags "$TMP/deploy.config.json" backendImageTag "$REG/demo-backend@$DIGEST_B"
)"
case "$output" in
  *"demo-backend@$DIGEST_A"*"demo-backend@$DIGEST_B"*) ok "write-back prints old and new" ;;
  *) bad "write-back prints old and new: $output" ;;
esac

# 15. Only the services whose override arrived are written (deploy.sh's scope).
write_config
cp "$TMP/deploy.config.json" "$TMP/scope.json"
result="$(
  source "$LIB"
  FRONTEND_IMAGE_TAG="$REG/demo-frontend@$DIGEST_A"
  resolve_image_tags "$TMP/scope.json"
  pending_image_writes | cut -f1 | tr '\n' ','
)"
[ "$result" = "frontendImageTag," ] && ok "write set follows the injected overrides" \
  || bad "write set follows the injected overrides: $result"

if [ "$failures" -eq 0 ]; then
  echo "all image tag tests passed"
else
  echo "$failures image tag test(s) failed" >&2
  exit 1
fi