#!/usr/bin/env bash
# Behaviour tests for the first boot in start.sh (ADR-080).
#
# The contract under test: on a freshly rebuilt host the UI image is published by
# its own pipeline and may not exist yet. The boot must still succeed and bring
# up everything else (including the edge), and it must include the UI once the
# image is there. `compose pull` pulls profile-disabled services, so a missing UI
# image used to abort the boot before `up -d` ran at all.
#
# Pure bash: docker and aws are stubbed, no network, no daemon.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/../scripts"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

# A deploy payload shaped like the one the backend image carries.
FIXTURE="$TMP/fixture"
mkdir -p "$FIXTURE/scripts"
for f in compose.framework.yml compose.datastores.yml compose.application.yml Caddyfile.tmpl; do
  : >"$FIXTURE/$f"
done
cp "$SRC/lib.sh" "$FIXTURE/scripts/lib.sh"
cat >"$FIXTURE/scripts/render-env.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH

# Stubs: docker logs every call and fails only the UI pull; aws hands out a token.
BIN="$TMP/bin"
mkdir -p "$BIN"
cat >"$BIN/docker" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/calls.log"
# The host asks compose which services it resolves; answer like the real model.
if [ "\$1" = "compose" ] && [[ "\$*" == *"config --services"* ]]; then
  printf '%s\n' postgres backend frontend caddy db-seed
  exit 0
fi
if [ "\$1" = "pull" ] && [ "\$UI_PULL_FAILS" = "1" ]; then
  case "\$2" in *-frontend:*) exit 1 ;; esac
fi
if [ "\$1" = "cp" ]; then
  cp -R "$FIXTURE/." "\${@: -1}" || exit 1
fi
if [ "\$1" = "create" ]; then
  echo "cid-fake"
fi
exit 0
SH
cat >"$BIN/aws" <<'SH'
#!/usr/bin/env bash
echo "ecr-token"
SH
chmod +x "$BIN/docker" "$BIN/aws"

run_start() {
  local ui_pull_fails="$1"
  local install="$TMP/install-$ui_pull_fails"
  rm -rf "$install" "$TMP/calls.log"
  mkdir -p "$install/scripts"
  cp "$SRC/start.sh" "$SRC/lib.sh" "$install/scripts/"
  chmod 0755 "$install/scripts/"*.sh
  cat >"$install/deploy.config.json" <<'JSON'
{
  "region": "us-east-1",
  "backendImageTag": "123456789012.dkr.ecr.us-east-1.amazonaws.com/demo-backend:backend-sha",
  "frontendImageTag": "123456789012.dkr.ecr.us-east-1.amazonaws.com/demo-frontend:ui-sha",
  "ecrRepositoryPrefix": "123456789012.dkr.ecr.us-east-1.amazonaws.com",
  "appName": "demo"
}
JSON
  PATH="$BIN:$PATH" UI_PULL_FAILS="$ui_pull_fails" bash "$install/scripts/start.sh" >"$TMP/start-$ui_pull_fails.log" 2>&1
  echo "$?"
}

# 0. The edge must not declare a dependency on the UI. Compose resolves that
#    dependency (and pulls its image) even when the UI profile is off, which is
#    what made a UI-less boot impossible.
if grep -A12 '^  caddy:' "$SCRIPT_DIR/../compose.framework.yml" | grep -q '^      frontend:'; then
  bad "caddy still depends on the frontend service"
else
  ok "edge has no UI dependency"
fi

# 1. A missing UI image must not abort the first boot.
status="$(run_start 1)"
[ "$status" = "0" ] && ok "boot succeeds without the UI image" || bad "boot exit was $status: $(tail -3 "$TMP/start-1.log")"

up_line="$(grep -E '^compose .*up -d' "$TMP/calls.log" | tail -1)"
case "$up_line" in
  *caddy*) ok "edge starts without the UI image" ;;
  *) bad "edge missing from: $up_line" ;;
esac
case "$up_line" in
  *frontend*) bad "UI started without its image: $up_line" ;;
  *) ok "UI skipped while its image is absent" ;;
esac
if grep -E '^compose .*pull' "$TMP/calls.log" | grep -q 'frontend'; then
  bad "pull still requests the absent UI image"
else
  ok "pull is limited to available services"
fi

# 2. Once the UI image exists the same boot brings it up.
status="$(run_start 0)"
[ "$status" = "0" ] && ok "boot succeeds with the UI image" || bad "boot exit was $status: $(tail -3 "$TMP/start-0.log")"
up_line="$(grep -E '^compose .*up -d' "$TMP/calls.log" | tail -1)"
case "$up_line" in
  *frontend*) ok "UI starts when its image is available" ;;
  *) bad "UI missing from: $up_line" ;;
esac

if [ "$failures" -ne 0 ]; then
  echo "$failures start.sh behaviour test(s) failed" >&2
  exit 1
fi
echo "all start.sh behaviour tests passed"
