#!/usr/bin/env bash
# Behaviour tests for the deployment-plumbing assertion (ADR-093 D4/D5).
#
# The contract under test: after convergence no container of the stack may carry
# a deployment plumbing key (the image references, the ECR prefix, the app name,
# the AWS region). Those keys are interpolation inputs for compose only; a
# container that reads one is reading a file it should not, which is what made
# unrelated releases recreate services.
#
# Pure bash: docker and compose are stubbed, no daemon, no network.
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

# Container bookkeeping: that container is a service's newest one.
set_container() {
  local svc="$1" cid="$2" env="${3:-}"
  printf '%s\t%s\n' "$svc" "$cid" >"$TMP/containers"
  mkdir -p "$TMP/env"
  if [ -n "$env" ]; then
    printf '%s\n' "$env" >"$TMP/env/$cid"
  fi
}

compose_stub() {
  case "$1 $2" in
    "ps -aq") awk -F'\t' -v s="$3" '$1 == s {print $2}' "$TMP/containers" ;;
    "config --services") cut -f1 "$TMP/containers" ;;
    *) : ;;
  esac
}

BIN="$TMP/bin"
mkdir -p "$BIN"
cat >"$BIN/docker" <<SH
#!/usr/bin/env bash
if [ "\$1" = "inspect" ]; then
  case "\$3" in
    *Config.Env*)
      [ -f "$TMP/env/\$4" ] && cat "$TMP/env/\$4"
      exit 0
      ;;
    *) echo "running none 0"; exit 0 ;;
  esac
fi
exit 0
SH
chmod +x "$BIN/docker"
export PATH="$BIN:$PATH"

# 1. A stack whose containers read only their own keys passes.
set_container backend cid-backend "NODE_ENV=production"
result="$(
  source "$LIB"
  COMPOSE=compose_stub
  assert_no_plumbing_env backend 2>&1
)"
status=$?
[ "$status" -eq 0 ] && ok "clean stack passes" || bad "clean stack passes: $result"

# 2. A long-running service carrying an image reference fails and names it.
set_container backend cid-backend \
  "NODE_ENV=production
BACKEND_IMAGE=1234.dkr.ecr.us-east-1.amazonaws.com/demo-backend@sha256:aaaa"
result="$(
  source "$LIB"
  COMPOSE=compose_stub
  assert_no_plumbing_env backend 2>&1
)"
status=$?
if [ "$status" -ne 0 ] && printf '%s' "$result" | grep -q "backend:BACKEND_IMAGE"; then
  ok "image reference in a container fails the release"
else
  bad "image reference in a container fails the release: status=$status output=$result"
fi

# 3. The app name and the region are plumbing too.
set_container frontend cid-frontend "APP_NAME=demo"
result="$(
  source "$LIB"
  COMPOSE=compose_stub
  assert_no_plumbing_env frontend 2>&1
)"
status=$?
if [ "$status" -ne 0 ] && printf '%s' "$result" | grep -q "frontend:APP_NAME"; then
  ok "app name in a container fails the release"
else
  bad "app name in a container fails the release: status=$status output=$result"
fi

set_container frontend cid-frontend "AWS_REGION=us-east-1"
result="$(
  source "$LIB"
  COMPOSE=compose_stub
  assert_no_plumbing_env frontend 2>&1
)"
status=$?
if [ "$status" -ne 0 ] && printf '%s' "$result" | grep -q "frontend:AWS_REGION"; then
  ok "region in a container fails the release"
else
  bad "region in a container fails the release: status=$status output=$result"
fi

# 4. An exited one-shot is inspected the same way: it read the same env surface.
set_container postgres-migrate cid-migrate \
  "PRISMA_DATABASE_URL=postgresql://x
ECR_REPOSITORY_PREFIX=1234.dkr.ecr.us-east-1.amazonaws.com"
result="$(
  source "$LIB"
  COMPOSE=compose_stub
  assert_no_plumbing_env postgres-migrate 2>&1
)"
status=$?
if [ "$status" -ne 0 ] && printf '%s' "$result" | grep -q "postgres-migrate:ECR_REPOSITORY_PREFIX"; then
  ok "exited one-shot is inspected"
else
  bad "exited one-shot is inspected: status=$status output=$result"
fi

# 5. A service the stack no longer has a container for is skipped, not failed.
: >"$TMP/containers"
result="$(
  source "$LIB"
  COMPOSE=compose_stub
  assert_no_plumbing_env absent-service 2>&1
)"
status=$?
[ "$status" -eq 0 ] && ok "absent service is skipped" || bad "absent service is skipped: $result"

if [ "$failures" -eq 0 ]; then
  echo "all plumbing key tests passed"
else
  echo "$failures plumbing key test(s) failed" >&2
  exit 1
fi