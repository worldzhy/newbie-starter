#!/usr/bin/env bash
# Behaviour tests for the registry credential dispatch (devbie ADR-107 D1/D5).
#
# The contract under test: which credential a pull uses is decided by the image
# reference and by the shape of the environment secret, never by the host's
# preference. A release whose images all come from a public package logs in to
# nothing; a private registry works once the secret carries the pair; half a pair
# is refused before the pull, naming the missing key; ECR keeps using the
# instance role; and `DOCKER_AUTH_CONFIG` overrides the pair for every registry.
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
    # Record the whole call: the registry is the last argument, the username
    # follows `--username`.
    printf '%s\n' "$*" >>"$DOCKER_LOGIN_LOG"
    [ "${DOCKER_LOGIN_FAILS:-0}" = "1" ] && exit 1
    ;;
  image)
    [ "${DOCKER_IMAGE_LOCAL:-0}" = "1" ] || exit 1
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

# 1. A public package: no credential in the secret, so nothing is logged in to.
compose_json "$COMPOSE_JSON" "ghcr.io/acme/app@sha256:aaa"
reset_login_log
run_login '{"APP_KEY":"one"}' && ok "a release with no registry credential runs the dispatch" \
  || bad "a release with no registry credential runs the dispatch"
[ -z "$(login_lines)" ] && ok "a public package logs in to nothing" \
  || bad "a public package logs in to nothing: $(login_lines)"

# 2. Half a pair is refused before the pull, and the refusal names the key.
if run_login '{"REGISTRY_USERNAME":"robot"}'; then
  bad "a username without a token is refused"
else
  ok "a username without a token is refused"
fi
if run_login '{"REGISTRY_TOKEN":"secret"}'; then
  bad "a token without a username is refused"
else
  ok "a token without a username is refused"
fi
[ -z "$(login_lines)" ] && ok "a refused pair never reaches docker login" \
  || bad "a refused pair never reaches docker login: $(login_lines)"

# 3. The pair, once complete, logs in to the registry the reference names.
reset_login_log
run_login '{"REGISTRY_USERNAME":"robot","REGISTRY_TOKEN":"secret"}' \
  && ok "a complete pair runs the dispatch" || bad "a complete pair runs the dispatch"
grep -q -- '--username robot --password-stdin ghcr.io' "$DOCKER_LOGIN_LOG" 2>/dev/null \
  && ok "a complete pair logs in to the image's registry" \
  || bad "a complete pair logs in to the image's registry: $(login_lines)"

# 4. ECR is unchanged: the instance role's token, one registry, no pair needed.
compose_json "$COMPOSE_JSON" "123456789012.dkr.ecr.us-east-1.amazonaws.com/app@sha256:aaa"
reset_login_log
run_login '{}' && ok "an ECR reference runs the dispatch" || bad "an ECR reference runs the dispatch"
grep -q -- '--username AWS --password-stdin 123456789012.dkr.ecr.us-east-1.amazonaws.com' "$DOCKER_LOGIN_LOG" 2>/dev/null \
  && ok "an ECR reference uses the instance role" \
  || bad "an ECR reference uses the instance role: $(login_lines)"

# 5. Several registries in one release each get their own decision.
compose_json "$COMPOSE_JSON" "ghcr.io/acme/app@sha256:aaa" "quay.io/acme/engine@sha256:bbb"
reset_login_log
run_login '{"REGISTRY_USERNAME":"robot","REGISTRY_TOKEN":"secret"}' \
  && ok "a mixed release runs the dispatch" || bad "a mixed release runs the dispatch"
[ "$(wc -l <"$DOCKER_LOGIN_LOG" 2>/dev/null | tr -d ' ')" = "2" ] \
  && ok "a mixed release logs in to each registry once" \
  || bad "a mixed release logs in to each registry once: $(login_lines)"

# 6. DOCKER_AUTH_CONFIG overrides the pair and writes one credential file.
compose_json "$COMPOSE_JSON" "ghcr.io/acme/app@sha256:aaa" "quay.io/acme/engine@sha256:bbb"
reset_login_log
run_login '{"REGISTRY_USERNAME":"robot","REGISTRY_TOKEN":"secret","DOCKER_AUTH_CONFIG":"{\"auths\":{}}"}'
[ -z "$(login_lines)" ] && ok "DOCKER_AUTH_CONFIG suppresses docker login" \
  || bad "DOCKER_AUTH_CONFIG suppresses docker login: $(login_lines)"
[ "$(cat "$HOME/.docker/config.json" 2>/dev/null)" = '{"auths":{}}' ] \
  && ok "DOCKER_AUTH_CONFIG is written as the credential file" \
  || bad "DOCKER_AUTH_CONFIG is written as the credential file"
[ "$(ls -l "$HOME/.docker/config.json" 2>/dev/null | cut -c1-10)" = "-rw-------" ] \
  && ok "the credential file is private" \
  || bad "the credential file is private: $(ls -l "$HOME/.docker/config.json" 2>/dev/null | cut -c1-10)"

# 7. A failed login keeps the run alive only when every image is already local.
reset_login_log
(
  export PATH="$TMP/bin:$PATH" DOCKER_LOGIN_FAILS=1
  ENV_SECRET_JSON='{"REGISTRY_USERNAME":"robot","REGISTRY_TOKEN":"secret"}'
  export ENV_SECRET_JSON
  registry_login
) >/dev/null 2>&1 \
  && bad "a failed login without local images is fatal" || ok "a failed login without local images is fatal"

(
  export PATH="$TMP/bin:$PATH" DOCKER_LOGIN_FAILS=1 DOCKER_IMAGE_LOCAL=1
  ENV_SECRET_JSON='{"REGISTRY_USERNAME":"robot","REGISTRY_TOKEN":"secret"}'
  export ENV_SECRET_JSON
  registry_login
) >/dev/null 2>&1 \
  && ok "a failed login replays when every image is local" \
  || bad "a failed login replays when every image is local"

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