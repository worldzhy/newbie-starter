#!/usr/bin/env bash
# Behaviour tests for the registry credential path (devbie ADR-107 D1/D5).
#
# The contract under test: which credential a pull uses is decided by the shape
# of the environment secret, never by the host's preference. A release with no
# credential runs anonymously (the public-package path); `DOCKER_AUTH_CONFIG` is
# written once as docker's own credential file and covers every registry the
# release names, mixed ones included; a value docker could not read is refused
# before the pull; ECR keeps using the instance role; and the write survives the
# transport that runs it, which has no HOME (SSM, measured 2026-12-24).
#
# Pure bash + jq: no docker, no AWS, no network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$SCRIPT_DIR/../scripts/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

INSTALL_DIR="$TMP/install"
mkdir -p "$INSTALL_DIR" "$TMP/bin"
ENVIRONMENT=staging
AWS_REGION=us-east-1
HOME="$TMP/home"
mkdir -p "$HOME"
export INSTALL_DIR ENVIRONMENT AWS_REGION HOME

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

source "$LIB"

# compose_json FILE IMAGE... — a compose model whose rows carry these images.
compose_json() {
  local file="$1" index=0 image rows=""
  shift
  for image in "$@"; do
    index=$((index + 1))
    rows="${rows}${rows:+,}\"svc${index}\":{\"image\":\"${image}\"}"
  done
  printf '{"services":{%s}}\n' "$rows" >"$file"
}

cat >"$TMP/bin/compose" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"config --format json"*) cat "$COMPOSE_JSON" ;;
esac
exit 0
STUB

cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  login)
    # Record the whole call: the registry is the last argument.
    printf '%s\n' "$*" >>"$DOCKER_LOGIN_LOG"
    ;;
esac
exit 0
STUB

cat >"$TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --region) shift 2; set -- "$@" ;;
esac
case "${1:-}" in
  ecr)
    [ "${2:-}" = "get-login-password" ] || exit 1
    printf 'ecr-token\n'
    ;;
  *) exit 1 ;;
esac
STUB

chmod +x "$TMP/bin/compose" "$TMP/bin/docker" "$TMP/bin/aws"
COMPOSE="$TMP/bin/compose"
COMPOSE_JSON="$TMP/compose.json"
DOCKER_LOGIN_LOG="$TMP/docker-login.log"
AUTH_FILE="$HOME/.docker/config.json"
export COMPOSE COMPOSE_JSON DOCKER_LOGIN_LOG

run_login() {
  # Run registry_login in a subshell so a refusal cannot take the suite down.
  (
    export PATH="$TMP/bin:$PATH"
    ENV_SECRET_JSON="$1"
    export ENV_SECRET_JSON
    registry_login
  ) >/dev/null 2>&1
}

login_lines() { [ -f "$DOCKER_LOGIN_LOG" ] && cat "$DOCKER_LOGIN_LOG" || true; }
reset_login_log() { rm -f "$DOCKER_LOGIN_LOG"; }
reset_auth_file() { rm -rf "$HOME/.docker"; }

# 1. A public package: no credential in the secret, so nothing is logged in to
#    and no credential file is written.
compose_json "$COMPOSE_JSON" "ghcr.io/acme/app@sha256:aaa"
reset_login_log
reset_auth_file
run_login '{"APP_KEY":"one"}' && ok "a release with no registry credential runs the dispatch" \
  || bad "a release with no registry credential runs the dispatch"
[ -z "$(login_lines)" ] && ok "a public package logs in to nothing" \
  || bad "a public package logs in to nothing: $(login_lines)"
[ ! -e "$AUTH_FILE" ] && ok "a public package writes no credential file" \
  || bad "a public package writes no credential file"

# 2. A value docker could not read is refused before the pull, and nothing is
#    written.
reset_auth_file
if run_login '{"DOCKER_AUTH_CONFIG":"not-json"}'; then
  bad "a malformed DOCKER_AUTH_CONFIG is refused"
else
  ok "a malformed DOCKER_AUTH_CONFIG is refused"
fi
[ ! -e "$AUTH_FILE" ] && ok "a refused credential writes no file" \
  || bad "a refused credential writes no file"

# 3. The credential file is written verbatim and private, without any
#    `docker login` call.
reset_login_log
reset_auth_file
run_login '{"DOCKER_AUTH_CONFIG":"{\"auths\":{\"ghcr.io\":{\"auth\":\"aaa\"}}}"}' \
  && ok "DOCKER_AUTH_CONFIG runs the dispatch" || bad "DOCKER_AUTH_CONFIG runs the dispatch"
[ -z "$(login_lines)" ] && ok "DOCKER_AUTH_CONFIG needs no docker login" \
  || bad "DOCKER_AUTH_CONFIG needs no docker login: $(login_lines)"
[ "$(cat "$AUTH_FILE" 2>/dev/null)" = '{"auths":{"ghcr.io":{"auth":"aaa"}}}' ] \
  && ok "DOCKER_AUTH_CONFIG is written as the credential file" \
  || bad "DOCKER_AUTH_CONFIG is written as the credential file"
[ "$(ls -l "$AUTH_FILE" 2>/dev/null | cut -c1-10)" = "-rw-------" ] \
  && ok "the credential file is private" \
  || bad "the credential file is private: $(ls -l "$AUTH_FILE" 2>/dev/null | cut -c1-10)"

# 4. A release that mixes registries needs one spelling: the file covers both,
#    so no per-registry login exists to go wrong (the failure this replaced was
#    `docker login docker.io` with a GHCR credential, measured 2026-12-24).
compose_json "$COMPOSE_JSON" "ghcr.io/acme/app@sha256:aaa" "quay.io/acme/engine@sha256:bbb" "postgres@sha256:ccc"
reset_login_log
reset_auth_file
run_login '{"DOCKER_AUTH_CONFIG":"{\"auths\":{\"ghcr.io\":{\"auth\":\"aaa\"}}}"}' \
  && ok "a mixed release runs the dispatch" || bad "a mixed release runs the dispatch"
[ -z "$(login_lines)" ] && ok "a mixed release logs in to nothing" \
  || bad "a mixed release logs in to nothing: $(login_lines)"
[ -f "$AUTH_FILE" ] && ok "a mixed release is served by one credential file" \
  || bad "a mixed release is served by one credential file"

# 5. ECR is unchanged: the instance role's token, one registry, no file needed.
compose_json "$COMPOSE_JSON" "123456789012.dkr.ecr.us-east-1.amazonaws.com/app@sha256:aaa"
reset_login_log
reset_auth_file
run_login '{}' && ok "an ECR reference runs the dispatch" || bad "an ECR reference runs the dispatch"
grep -q -- '--username AWS --password-stdin 123456789012.dkr.ecr.us-east-1.amazonaws.com' "$DOCKER_LOGIN_LOG" 2>/dev/null \
  && ok "an ECR reference uses the instance role" \
  || bad "an ECR reference uses the instance role: $(login_lines)"

# 6. ECR next to a non-ECR registry: the derived token and the file coexist.
compose_json "$COMPOSE_JSON" "123456789012.dkr.ecr.us-east-1.amazonaws.com/app@sha256:aaa" "ghcr.io/acme/app@sha256:bbb"
reset_login_log
reset_auth_file
run_login '{"DOCKER_AUTH_CONFIG":"{\"auths\":{\"ghcr.io\":{\"auth\":\"aaa\"}}}"}' \
  && ok "an ECR-plus-GHCR release runs the dispatch" || bad "an ECR-plus-GHCR release runs the dispatch"
[ "$(grep -c . "$DOCKER_LOGIN_LOG" 2>/dev/null | tr -d ' ')" = "1" ] \
  && ok "only the ECR registry logs in" || bad "only the ECR registry logs in: $(login_lines)"
[ -f "$AUTH_FILE" ] && ok "the non-ECR registry still gets the credential file" \
  || bad "the non-ECR registry still gets the credential file"

# 7. The write survives a transport with no HOME (SSM's AWS-RunShellScript runs
#    the apply that way; `set -u` used to abort the whole deploy here).
reset_login_log
REAL_HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"
rm -rf "${REAL_HOME}/.docker"
(
  unset HOME
  export PATH="$TMP/bin:$PATH"
  ENV_SECRET_JSON='{"DOCKER_AUTH_CONFIG":"{\"auths\":{\"ghcr.io\":{\"auth\":\"aaa\"}}}"}'
  export ENV_SECRET_JSON
  registry_login
) >/dev/null 2>&1 \
  && ok "a credential file is written without HOME" \
  || bad "a credential file is written without HOME"
[ "$(cat "${REAL_HOME}/.docker/config.json" 2>/dev/null)" = '{"auths":{"ghcr.io":{"auth":"aaa"}}}' ] \
  && ok "the no-HOME write lands in the password entry's home" \
  || bad "the no-HOME write lands in the password entry's home"
rm -rf "${REAL_HOME}/.docker"

# 8. A reference without a registry host belongs to Docker Hub.
[ "$(registry_of_ref "repo/app@sha256:aaa")" = "docker.io" ] \
  && ok "a bare namespace is Docker Hub" || bad "a bare namespace is Docker Hub"
[ "$(registry_of_ref "ghcr.io/acme/app@sha256:aaa")" = "ghcr.io" ] \
  && ok "a dotted first segment is the registry" || bad "a dotted first segment is the registry"
[ "$(registry_of_ref "localhost/app@sha256:aaa")" = "localhost" ] \
  && ok "localhost is a registry" || bad "localhost is a registry"

if [ "$failures" -eq 0 ]; then
  echo "all registry login tests passed"
else
  echo "$failures registry login test(s) failed" >&2
  exit 1
fi