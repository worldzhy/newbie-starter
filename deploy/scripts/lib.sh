#!/usr/bin/env bash
# Shared helpers for the instance-side deploy scripts. Sourced, never executed.
#
# The instance holds facts, not logic (devbie ADR-096 D4, ADR-098 D3): it
# exports its actual state and applies one approved release. Rendering, packing
# and identifying a release happen in CI, so no renderer, declaration or
# difference logic lives here (ADR-097 D3, ADR-098 D1).
#
#   env.config.json  environment identity, written once — by
#                    `deploy/host/install-host.sh` from the instance tags, or by
#                    the operator ahead of it (ADR-106 D1):
#                    {"region", "secretId", "appName", "environment", "approvalRequired"}
#   compose.yml      the applied release bundle: the members CI archives under
#   Caddyfile        releases/<releaseId>/ in the release bucket, listed by the
#   env.keys.json    bundle's own members.json (ADR-101 D3). `--apply` fetches
#   release.json     the list and what it names, verifies the list's digest and
#   runtime-images.json
#                    then every member's, and only then replaces the copies at
#                    the install root (ADR-098 D5). A member the list adds later
#                    needs no change here: the set is data, not code.
#                    name → digest for images no compose row names: the
#                    containers a row's code creates at run time. `--apply`
#                    pulls every ref in it (ADR-099 D4).
#   deployed.json    what runs now: per row the container, the image, when it
#                    went live and which release put it there; plus environment,
#                    releaseId, deployedAt, secretDigest — written by `--apply`
#   events.jsonl     append-only history — written only by `--apply`
#
# The environment secret supplies the runtime keys and `RELEASE_BUCKET`, the
# bucket the pipeline archives `releases/<releaseId>/` under (ADR-098 D1).
#
# Schema examples use placeholders on purpose: no host literals may appear
# in framework files.

ENV_CONFIG_SCHEMA='{"region": "<aws-region>", "secretId": "<stack>/<env>/env", "appName": "<app name, e.g. myapp>", "environment": "<staging|production>", "approvalRequired": "<true|false>"}'

# `release.json` carries schemaVersion 1 (devbie ADR-098 D1, @devbie/deploy-stack).
RELEASE_SCHEMA_VERSION=1

# The member that carries the identity: the file list `releaseId` hashes
# (ADR-101 D3). Every other member is named by it, so this host never has to
# know a member set it was not built for.
BUNDLE_MEMBERS="members.json"
BUNDLE_MEMBERS_SCHEMA_VERSION=2
RELEASES_PREFIX="releases"

DEPLOYED_FILE="deployed.json"
EVENTS_FILE="events.jsonl"

# die MESSAGE — fail fast with one line of context. Before install_failure_trap
# runs (the host config checks) that line is all there is; afterwards it also
# routes through report_deploy_failure, because an explicit `exit` never fires
# the ERR trap and framework-integrity failures would otherwise stay bare
# (R37-03). BASH_LINENO[0] keeps the reported line at die's caller.
die() {
  echo "[$(date '+%Y-%m-%dT%H:%M:%S%z')] ERROR: $*" >&2
  if [ "${DEPLOY_FAILURE_TRAP:-0}" -eq 1 ]; then
    report_deploy_failure 1 "${BASH_LINENO[0]:-?}"
  fi
  exit 1
}

# require_config FILE SCHEMA KEY... — die unless the file exists and every
# listed key resolves to a non-empty value.
require_config() {
  local file="$1" schema="$2"; shift 2
  if [ ! -f "$file" ]; then
    die "host config not found: $file
Expected schema: $schema
Create it once on this host; deploys never overwrite it."
  fi
  local k v missing=""
  for k in "$@"; do
    v="$(jq -r --arg k "$k" '.[$k] // ""' "$file" 2>/dev/null || true)"
    [ -n "$v" ] || missing="$missing $k"
  done
  [ -z "$missing" ] || die "host config $file has empty key(s):$missing
Expected schema: $schema"
}

# json_val FILE KEY — echo the (already validated) key's value.
json_val() { jq -r --arg k "$2" '.[$k] // ""' "$1"; }

# --- Clock and hashing -------------------------------------------------------

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# sha256_text — hash stdin as hex; the platform has sha256sum or shasum.
sha256_text() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

# sha256_file PATH — hash one file's bytes as hex.
sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# resolve_region CONFIG_FILE — echo the AWS region. Precedence: the config
# file's "region" key (if present and non-empty), then the EC2 instance
# metadata service, then a hard error.
resolve_region() {
  local file="$1" region="" token
  if [ -f "$file" ]; then
    region="$(jq -r '.region // ""' "$file" 2>/dev/null || true)"
  fi
  if [ -z "$region" ]; then
    token="$(curl -sf --max-time 60 -X PUT http://169.254.169.254/latest/api/token \
      -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' || true)"
    if [ -n "$token" ]; then
      region="$(curl -sf --max-time 60 -H "X-aws-ec2-metadata-token: $token" \
        http://169.254.169.254/latest/meta-data/placement/region || true)"
    fi
  fi
  [ -n "$region" ] || die "region unresolved: set \"region\" in $file (IMDS unavailable)"
  echo "$region"
}

# --- The environment secret --------------------------------------------------
#
# The secret is the environment's key-value surface; the rendered env file is
# only compose interpolation input, because the bundled compose model inlines
# each service's `environment` from the keys its row declares (ADR-096 D7).

# load_env_secret — fetch the environment secret once per run into
# ENV_SECRET_JSON. It must be called in this shell, never inside `$(…)`: a
# failed read has to abort the run here, because a command substitution would
# hand the empty string to the renderer (R113-01).
load_env_secret() {
  [ -z "${ENV_SECRET_FETCHED:-}" ] || return 0
  local secret_id
  secret_id="$(json_val "$ENV_CONFIG" secretId)"
  ENV_SECRET_JSON="$(aws --region "$AWS_REGION" secretsmanager get-secret-value \
    --secret-id "$secret_id" --query SecretString --output text)" \
    || die "could not read secret $secret_id"
  [ -n "$ENV_SECRET_JSON" ] || die "secret $secret_id is empty"
  ENV_SECRET_FETCHED=1
}

# secret_value KEY — echo one secret value (empty when the key is absent).
secret_value() { printf '%s' "$ENV_SECRET_JSON" | jq -r --arg k "$1" '.[$k] // ""'; }

# secret_keys_json — the secret's key set, sorted. Key names are not secrets;
# the values never leave this host.
secret_keys_json() { printf '%s' "$ENV_SECRET_JSON" | jq -c 'keys | sort'; }

# secret_digest — sha256 of the secret's canonical JSON, values included and
# the order dropped (ADR-098 D7). Compared with `deployed.json` to tell "the
# secret changed but was never applied" apart from "nothing changed".
secret_digest() { printf '%s' "$ENV_SECRET_JSON" | jq -S -c . | tr -d '\n' | sha256_text; }

# render_env_file SECRET_JSON DEST — write the secret as KEY=VALUE lines for
# compose interpolation. jq -R escapes newlines as \n; the shell never re-parses
# these lines, they are written raw and compose reads them line by line with
# "export KEY=VALUE" semantics. The mode is 600 because the file holds the
# secret's values; the caller's umask is restored before returning. The file is
# replaced atomically: an empty secret or a failed transform must leave the
# previous file in place (R113-01).
render_env_file() {
  local secret="$1" dest="$2" old_umask tmp
  [ -n "$secret" ] || die "refusing to render $dest: the secret body is empty"
  old_umask="$(umask)"
  umask 077
  tmp="$(mktemp "${dest}.XXXXXX")" || {
    umask "$old_umask"
    die "cannot create a temporary file next to $dest"
  }
  if ! printf '%s' "$secret" \
    | jq -r 'to_entries[] | "\(.key)=\(.value | tostring | gsub("\n"; "\\n"))"' >"$tmp"; then
    rm -f "$tmp"
    umask "$old_umask"
    die "could not render $dest from the secret"
  fi
  if ! mv -f "$tmp" "$dest"; then
    rm -f "$tmp"
    umask "$old_umask"
    die "could not replace $dest"
  fi
  umask "$old_umask"
  chmod 600 "$dest"
}

# secret_value_changes_json APPLIED_ENV_FILE LIVE_ENV_FILE — name the keys whose
# value differs between the secret this host applied and the secret it reads now
# (ADR-098 D7): `changed` (rendered differently), `added` (only in the live
# secret) and `removed` (only in what was applied). Both sides come out of
# `render_env_file`, so the escape can never make equal values look different.
# Key names are not secrets — the observed state already reports the whole key
# set — and the values stay on this host: only names are echoed. `null` when
# there is no applied env file: a host that never converged has nothing to differ
# from, and an absent answer must not read as "nothing changed".
secret_value_changes_json() {
  local applied="$1" live="$2"
  [ -f "$applied" ] || {
    printf 'null'
    return 0
  }
  awk '
    FNR == NR {
      eq = index($0, "=")
      if (eq == 0) next
      applied[substr($0, 1, eq - 1)] = substr($0, eq + 1)
      next
    }
    {
      eq = index($0, "=")
      if (eq == 0) next
      live[substr($0, 1, eq - 1)] = substr($0, eq + 1)
    }
    END {
      for (key in live) {
        if (!(key in applied)) print "added\t" key
        else if (live[key] != applied[key]) print "changed\t" key
      }
      for (key in applied) if (!(key in live)) print "removed\t" key
    }' "$applied" "$live" \
    | jq -Rcs '
      split("\n") | map(select(length > 0) | split("\t"))
      | {changed: [.[] | select(.[0] == "changed") | .[1]] | sort,
         added: [.[] | select(.[0] == "added") | .[1]] | sort,
         removed: [.[] | select(.[0] == "removed") | .[1]] | sort}'
}

# --- The compose model -------------------------------------------------------
#
# The applied bundle carries one compose file (ADR-096 D1). It carries `name:`,
# so the project name is a fact of the release, not of the host config.
# Interpolation reads an env file the caller rendered from the secret;
# `--env-file` replaces the implicit `.env`, so a read-only run can interpolate
# through a temporary file and leave the install root untouched.

# init_compose [ENV_FILE] — build the compose command every script shares.
init_compose() {
  local env_file="${1:-${INSTALL_DIR}/.env}"
  COMPOSE="docker compose --project-directory ${INSTALL_DIR} -f ${INSTALL_DIR}/compose.yml --env-file ${env_file}"
}

# desired_images — echo "service<TAB>image" for every service in the applied
# model, i.e. the references this release runs.
desired_images() {
  $COMPOSE config --format json 2>/dev/null \
    | jq -r '.services // {} | to_entries[] | "\(.key)\t\(.value.image // "")"' 2>/dev/null || true
}

# is_one_shot SERVICE — true when the service's row declares `restart: "no"`,
# which is the only one-shot marker (ADR-096 D8, ADR-098 D9). The declaration
# validator forbids a healthcheck on such a row and requires one on every
# long-running row, so the model is never ambiguous. The answer is cached per
# run: the model cannot change while a verb runs.
is_one_shot() {
  if [ -z "${ONE_SHOT_SERVICES+x}" ]; then
    ONE_SHOT_SERVICES="$($COMPOSE config --format json 2>/dev/null \
      | jq -r '.services // {} | to_entries[] | select(.value.restart == "no") | .key' || true)"
  fi
  printf '%s\n' "$ONE_SHOT_SERVICES" | grep -qx "$1"
}

# service_running SERVICE — true when the applied stack has SERVICE running.
service_running() {
  $COMPOSE ps --services --status running 2>/dev/null | grep -qx "$1"
}

# registry_login — authenticate docker against every registry this release pulls
# from. Which credential applies is decided by the reference and by the secret's
# shape, never by the host's preference (ADR-107 D1), and the first match wins:
#
#   1. `*.dkr.ecr.*`              the instance role's token (unchanged);
#   2. the secret carries `DOCKER_AUTH_CONFIG`
#                                 written to ~/.docker/config.json, which covers
#                                 every registry (the escape hatch for a release
#                                 that mixes two);
#   3. another registry, both keys `docker login` with that pair;
#   4. another registry, no keys  no login: the public-package path, where only
#                                 the pull can answer "is this private?";
#   5. another registry, one key  refuse, naming the missing key.
#
# Rule 5 is why the pair is read together: "no keys" is a valid today-state (a
# public package pulls anonymously), while half a pair never is — it fails much
# later, inside `docker login` or the pull, with a message that never names the
# secret. Both keys live in the environment secret and are read here, never
# declared in `deploy/stack.yml`: an `env:` row renders into the containers'
# environment and would hand the registry credential to the application (D3).
registry_login() {
  local ref registry seen=" " auth_config
  auth_config="$(secret_value DOCKER_AUTH_CONFIG)"
  while IFS=$'\t' read -r _ ref; do
    [ -n "$ref" ] || continue
    registry="$(registry_of_ref "$ref")"
    case "$seen" in *" ${registry} "*) continue ;; esac
    seen="${seen}${registry} "
    case "$registry" in
      *.dkr.ecr.*) ecr_login_registry "$registry" ;;
      *)
        if [ -n "$auth_config" ]; then
          install_docker_auth_config "$auth_config"
        else
          login_registry_with_pair "$registry"
        fi
        ;;
    esac
  done < <(desired_images)
}

# registry_of_ref REF — the registry a reference pulls from. A first segment
# without a dot, a colon or `localhost` is a Docker Hub namespace, not a host.
registry_of_ref() {
  local ref="$1" first
  case "$ref" in
    */*) first="${ref%%/*}" ;;
    *) printf '%s' docker.io; return 0 ;;
  esac
  case "$first" in
    *.* | *:* | localhost) printf '%s' "$first" ;;
    *) printf '%s' docker.io ;;
  esac
}

# ecr_login_registry REGISTRY — the one registry an instance role can serve.
# A failure warns instead of aborting: the images may already be local, and the
# pull reports the real cause.
ecr_login_registry() {
  local registry="$1"
  if ! aws --region "$AWS_REGION" ecr get-login-password 2>/dev/null \
    | docker login --username AWS --password-stdin "$registry" >/dev/null; then
    echo "WARNING: could not log in to $registry; continuing with the local images" >&2
  fi
}

# install_docker_auth_config JSON — hand docker the whole credential file the
# secret carries. One write per run; the file is private because it holds tokens.
install_docker_auth_config() {
  local auth_config="$1" dir="${HOME}/.docker"
  [ -z "${DOCKER_AUTH_CONFIG_INSTALLED:-}" ] || return 0
  mkdir -p "$dir" || die "could not create $dir for DOCKER_AUTH_CONFIG"
  (umask 077 && printf '%s' "$auth_config" >"${dir}/config.json") \
    || die "could not write ${dir}/config.json from DOCKER_AUTH_CONFIG"
  DOCKER_AUTH_CONFIG_INSTALLED=1
  echo "docker credentials written to ${dir}/config.json from DOCKER_AUTH_CONFIG" >&2
}

# login_registry_with_pair REGISTRY — the static credential pair (D1 rules 3–5).
login_registry_with_pair() {
  local registry="$1" user token
  user="$(secret_value REGISTRY_USERNAME)"
  token="$(secret_value REGISTRY_TOKEN)"
  [ -n "$user" ] || [ -n "$token" ] || return 0
  [ -n "$user" ] \
    || die "the environment secret sets REGISTRY_TOKEN but not REGISTRY_USERNAME; refusing to pull from $registry with half a credential pair (ADR-107 D1)"
  [ -n "$token" ] \
    || die "the environment secret sets REGISTRY_USERNAME but not REGISTRY_TOKEN; refusing to pull from $registry with half a credential pair (ADR-107 D1)"
  # stderr stays visible: a login that fails has to say why (D2).
  if printf '%s' "$token" | docker login --username "$user" --password-stdin "$registry" >/dev/null; then
    return 0
  fi
  if all_images_local; then
    echo "WARNING: could not log in to $registry as $user; continuing with the local images" >&2
    return 0
  fi
  die "could not log in to $registry as $user and not every image this release names is local; the pull would fail (ADR-107 D2)"
}

# all_images_local — true when every image the release names is already on this
# host, which is what makes "log in failed, keep going" a valid choice (an
# offline replay of the release the host already runs).
all_images_local() {
  local ref
  while IFS=$'\t' read -r _ ref; do
    [ -n "$ref" ] || continue
    docker image inspect "$ref" >/dev/null 2>&1 || return 1
  done < <(desired_images)
}

# runtime_image_refs DIR — echo the runtime image references the applied release
# carries, one per line, sorted (ADR-099 D2). An environment whose declaration
# ships none carries `{}`, so an empty answer is valid; a missing or unreadable
# file is not, because the caller cannot then tell "none" from "unknown".
runtime_image_refs() {
  local file="${1}/runtime-images.json"
  [ -f "$file" ] || {
    echo "the applied release carries no runtime-images.json" >&2
    return 1
  }
  jq -e 'type == "object"' "$file" >/dev/null 2>&1 || {
    echo "runtime-images.json is not a JSON object of name → digest" >&2
    return 1
  }
  jq -r 'to_entries | sort_by(.key)[] | .value' "$file"
}

# prepull_runtime_images DIR — pull every image the release names for containers
# that no compose row declares. `$COMPOSE pull` covers rows only, and these are
# created at run time by a row's code, so without this step the engine is simply
# missing when the code first needs it (ADR-099 D4). Failure is fatal: the stack
# keeps running the release that exists now.
prepull_runtime_images() {
  local dir="$1" refs ref total=0
  refs="$(runtime_image_refs "$dir")" \
    || die "cannot read the release's runtime images; refusing to converge without them"
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    case "$ref" in
      *@sha256:*) ;;
      *) die "runtime-images.json carries '${ref}', which is not a digest reference; refusing to pull a tag" ;;
    esac
    echo "pulling runtime image ${ref}" >&2
    docker pull "$ref" >/dev/null || die "could not pull runtime image ${ref}; no container was recreated"
    total=$((total + 1))
  done <<<"$refs"
  echo "runtime images ready: ${total}" >&2
}

# --- Container inspection ----------------------------------------------------
#
# `docker compose up -d` returning 0 only proves the containers were created;
# it says nothing about whether they came up. These helpers turn the exit code
# into an actual readiness judgement and make a failure explain itself instead
# of leaving a bare exit status behind (ADR-047).

# container_probe CONTAINER_ID — echo "<state> <health|none> <exit code>".
container_probe() {
  docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}}' \
    "$1" 2>/dev/null || echo "missing none 0"
}

# newest_container SERVICE — echo the id of the most recently created
# container for a service, exited ones included (a one-shot that already
# finished is exactly what the readiness gate needs to inspect).
newest_container() {
  local svc="$1" id ts best="" best_ts=""
  for id in $($COMPOSE ps -aq "$svc" 2>/dev/null); do
    ts="$(docker inspect --format '{{.Created}}' "$id" 2>/dev/null || true)"
    [ -n "$ts" ] || continue
    if [ -z "$best_ts" ] || [[ "$ts" > "$best_ts" ]]; then
      best="$id"
      best_ts="$ts"
    fi
  done
  echo "$best"
}

# ready_fail MESSAGE [EXIT_CODE] — fail the readiness gate with diagnostics.
# Plain `die` would exit without the ERR trap firing, so the one-shot logs that
# explain the failure would be lost. The exit code defaults to 1; callers pass
# the container's real code so CI can tell "migration failed" (1) apart from
# OOM-killed (137) or SIGTERM (143) (R37-02). BASH_LINENO[0] keeps the reported
# line pointing at the caller, not at this function.
ready_fail() {
  local code="${2:-1}"
  echo "[$(date '+%Y-%m-%dT%H:%M:%S%z')] ERROR: $1" >&2
  report_deploy_failure "$code" "${BASH_LINENO[0]:-?}"
}

# wait_for_services_ready SERVICE... — block until every service is ready:
# healthcheck → healthy, long-running → running, one-shot → exited(0).
# Polls every 5s up to DEPLOY_HEALTH_TIMEOUT (default 180s, which covers the
# framework healthcheck's start_period 40s + interval 30s x retries 3).
# unhealthy / dead / non-zero one-shot exits fail immediately.
wait_for_services_ready() {
  local timeout="${DEPLOY_HEALTH_TIMEOUT:-180}"
  local deadline=$((SECONDS + timeout))
  local pending svc cid state health code
  while :; do
    pending=""
    for svc in "$@"; do
      cid="$(newest_container "$svc")"
      if [ -z "$cid" ]; then
        pending="$pending $svc(no-container)"
        continue
      fi
      read -r state health code <<<"$(container_probe "$cid")"
      if is_one_shot "$svc"; then
        case "$state" in
          exited) [ "${code:-1}" -eq 0 ] || ready_fail "one-shot service $svc exited ${code}" "${code:-1}" ;;
          running | created) pending="$pending $svc($state)" ;;
          *) ready_fail "one-shot service $svc is $state (exit $code)" ;;
        esac
      else
        case "$state" in
          running)
            case "$health" in
              healthy | none) ;;
              starting) pending="$pending $svc(starting)" ;;
              *) ready_fail "service $svc is $health" ;;
            esac
            ;;
          created | restarting | paused) pending="$pending $svc($state)" ;;
          *) ready_fail "service $svc is $state (exit $code)" ;;
        esac
      fi
    done
    if [ -z "$pending" ]; then
      echo "readiness gate passed: $*"
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      ready_fail "readiness gate timed out after ${timeout}s:$pending"
    fi
    echo "waiting for readiness:$pending"
    sleep 5
  done
}

# report_deploy_failure CODE LINE — print the failing context plus the tail of
# every one-shot container's log, then exit with the original code. Output is
# bounded (40 + 80 lines per service) because SSM truncates plugin output at
# roughly 24k, and an unbounded dump would cut the root cause off again.
#
# One report per failure, across subshells too: with `set -E` the ERR trap also
# fires in the parent of a command substitution whose child already reported, so
# the same failure would print the whole report twice. Variables do not cross
# that boundary; a marker file named after the run's pid does (ADR-094 发现 3).
report_deploy_failure() {
  local code="${1:-1}" line="${2:-?}" svc cid state health exit_code shown=0 prisma_recovery=0 clickhouse_recovery=0
  trap - ERR
  if [ -n "${DEPLOY_FAILURE_MARKER:-}" ] && [ -e "$DEPLOY_FAILURE_MARKER" ]; then
    exit "$code"
  fi
  if [ -n "${DEPLOY_FAILURE_MARKER:-}" ]; then
    : >"$DEPLOY_FAILURE_MARKER" 2>/dev/null || true
  fi
  {
    echo
    echo "=== deploy failed: exit $code (${BASH_SOURCE[1]:-deploy.sh}:$line) ==="
  } >&2
  if [ -n "${COMPOSE:-}" ]; then
    {
      echo "--- compose ps -a ---"
      $COMPOSE ps -a 2>&1 | tail -n 40 || true
    } >&2
    for svc in $($COMPOSE config --services 2>/dev/null || true); do
      cid="$(newest_container "$svc")"
      [ -n "$cid" ] || continue
      read -r state health exit_code <<<"$(container_probe "$cid")"
      if is_one_shot "$svc"; then
        # Migration/seed one-shots only matter when they failed.
        [ "$state" = "exited" ] && [ "${exit_code:-0}" -ne 0 ] || continue
        # The recovery steps below are Prisma's: they only explain a failed
        # postgres-migrate, not an approval refusal, a bundle that failed its
        # digest check or a failed pull (ADR-094 发现 3).
        case "$svc" in
          postgres-migrate) prisma_recovery=1 ;;
          clickhouse-migrate) clickhouse_recovery=1 ;;
        esac
      else
        # Long-running services only matter when they are not serving.
        [ "$state" = "running" ] && [ "$health" != "unhealthy" ] && continue
      fi
      [ "$shown" -lt 5 ] || break
      shown=$((shown + 1))
      {
        echo "--- logs: $svc ($state/${health}, exit $exit_code) ---"
        docker logs --tail 80 "$cid" 2>&1 || true
      } >&2
    done
    if [ "$prisma_recovery" -eq 1 ]; then
      {
        echo "--- recovery ---"
        echo "  1. docker compose logs <service>   # confirm the failing statement"
        echo "  2. select * from _prisma_migrations where finished_at is null and rolled_back_at is null;"
        echo "  3. fix the data/guard cause, then mark the failed row rolled back:"
        echo "     docker compose run --rm --no-deps -T postgres-migrate npx prisma migrate resolve --rolled-back <migration_name>"
        echo "  4. apply the release again once the cause is fixed"
        echo "do not drop or rewrite data to get past a guard; it is protecting existing rows."
      } >&2
    fi
    if [ "$clickhouse_recovery" -eq 1 ]; then
      {
        echo "--- recovery ---"
        echo "  1. docker compose logs clickhouse-migrate   # confirm the failing statement"
        echo "  2. select * from _clickhouse_schema_migrations order by version;"
        echo "  3. fix the migration in the backend image as a new forward V<version> file"
        echo "  4. apply the release again once the fix is published"
        echo "never edit an applied migration in place; ClickHouse migrations only move forward."
      } >&2
    fi
  fi
  exit "$code"
}

# install_failure_trap — route any non-zero exit through report_deploy_failure.
# Call once, after COMPOSE / INSTALL_DIR are set. Requires `set -E` so the trap
# also fires inside functions. The marker lives in TMPDIR under this run's pid,
# which every subshell of the run shares.
install_failure_trap() {
  DEPLOY_FAILURE_TRAP=1
  DEPLOY_FAILURE_MARKER="${DEPLOY_FAILURE_MARKER:-${TMPDIR:-/tmp}/deploy-failure-$$}"
  # A pid can be reused after a reboot; a stale marker would silence the first
  # failure of this run.
  rm -f "$DEPLOY_FAILURE_MARKER" 2>/dev/null || true
  trap 'report_deploy_failure "$?" "$LINENO"' ERR
}

# --- Migration facts ---------------------------------------------------------
#
# What a database has applied is a fact the instance can read; what the release
# carries is a fact CI wrote into `release.json` (ADR-098 D8). `--observe`
# reports the applied sets, so it never pulls an image; `--apply` checks the
# applied rows against the image it just pulled, because a migration that was
# edited after being applied would fail there with a less specific message.

# image_run_sh IMAGE SCRIPT — run a POSIX shell snippet inside IMAGE without a
# network. Used to read migration payloads out of the image the release runs.
image_run_sh() {
  docker run --rm --network none --entrypoint sh "$1" -c "$2"
}

# backend_image — echo the reference the applied model runs for `backend`, or
# nothing when the model declares no such row. Migration payloads come from this
# image because it is the one the release deploys.
backend_image() {
  desired_images | awk -F'\t' '$1 == "backend" { print $2; exit }'
}

# postgres_applied_migrations — echo "name|checksum" for every applied Prisma
# migration. A database that has never been migrated has no table yet; the guard
# makes that "nothing applied" instead of a psql error.
postgres_applied_migrations() {
  if ! service_running postgres; then
    echo "postgres is not running; nothing is applied" >&2
    return 0
  fi
  printf '%s\n' \
    "SELECT CASE WHEN to_regclass('_prisma_migrations') IS NULL THEN '' ELSE (SELECT coalesce(string_agg(migration_name || '|' || checksum, E'\\n' ORDER BY migration_name), '') FROM _prisma_migrations WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL) END;" \
    | $COMPOSE exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tA' \
    || die "could not read _prisma_migrations from postgres"
}

# postgres_applied_migrations_json — the applied names as a JSON array.
postgres_applied_migrations_json() {
  postgres_applied_migrations | jq -Rcs 'split("\n") | map(select(length > 0) | split("|")[0])'
}

# clickhouse_module_roots — echo the --modules-root values declared by the
# clickhouse-migrate row, so the check scans exactly the trees the one-shot will
# scan.
clickhouse_module_roots() {
  $COMPOSE config --format json 2>/dev/null \
    | jq -r '.services["clickhouse-migrate"].command // []
             | if type == "array" then .[] else split(" ")[]
             end
             | select(startswith("--modules-root=")) | sub("^--modules-root="; "")'
}

# clickhouse_applied_versions — echo the versions `_clickhouse_schema_migrations`
# records. A host without a clickhouse-migrate row has no such migration surface.
clickhouse_applied_versions() {
  if ! $COMPOSE config --services 2>/dev/null | grep -qx clickhouse-migrate; then
    return 0
  fi
  if ! service_running clickhouse; then
    echo "clickhouse is not running; nothing is applied" >&2
    return 0
  fi
  local has_table
  has_table="$($COMPOSE exec -T clickhouse sh -c \
    'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --database "$CLICKHOUSE_DB" --query "EXISTS TABLE _clickhouse_schema_migrations"' \
    2>/dev/null | tr -d '[:space:]')" \
    || die "could not query clickhouse for _clickhouse_schema_migrations"
  [ "$has_table" = "1" ] || return 0
  $COMPOSE exec -T clickhouse sh -c \
    'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --database "$CLICKHOUSE_DB" --query "SELECT version FROM _clickhouse_schema_migrations ORDER BY version"' \
    2>/dev/null | tr -d '\r' \
    || die "could not read _clickhouse_schema_migrations from clickhouse"
}

# clickhouse_applied_versions_json — the applied versions as a JSON array.
clickhouse_applied_versions_json() {
  clickhouse_applied_versions | jq -Rcs 'split("\n") | map(select(length > 0)) | unique | sort'
}

# verify_migrations_against_image — refuse a database whose applied set the
# release image cannot explain: a migration that was edited after being applied,
# or an applied migration the image no longer carries. The image is the one this
# apply just pulled (ADR-098 D8), so the check reads the bytes that would run.
verify_migrations_against_image() {
  local applied shipped name checksum version file root
  local -A seen=()

  applied="$(postgres_applied_migrations)"
  while IFS='|' read -r name checksum; do
    [ -n "$name" ] || continue
    seen["$name"]="$checksum"
  done <<<"$applied"
  shipped="$(image_run_sh "$BACKEND_IMAGE" \
    'for f in prisma/migrations/*/migration.sql; do [ -f "$f" ] || continue; printf "%s|%s\n" "$(basename "$(dirname "$f")")" "$(sha256sum "$f" | cut -d" " -f1)"; done')" \
    || die "could not read prisma/migrations from $BACKEND_IMAGE"
  while IFS='|' read -r name checksum; do
    [ -n "$name" ] || continue
    if [ -n "${seen[$name]+x}" ]; then
      [ "${seen[$name]}" = "$checksum" ] \
        || die "migration $name was applied with a different checksum; add a new forward migration instead of editing it"
      unset "seen[$name]"
    fi
  done <<<"$shipped"
  [ "${#seen[@]}" -eq 0 ] || die "applied migration(s) missing from $BACKEND_IMAGE: ${!seen[*]}"

  seen=()
  while IFS= read -r version; do
    version="$(printf '%s' "$version" | tr -d '[:space:]')"
    [ -n "$version" ] || continue
    seen["$version"]=1
  done <<<"$(clickhouse_applied_versions)"
  if [ "${#seen[@]}" -gt 0 ]; then
    local roots
    roots="$(clickhouse_module_roots)" || die "could not read the clickhouse-migrate command from the compose model"
    [ -n "$roots" ] || die "clickhouse-migrate declares no --modules-root; the applied migrations cannot be checked"
    while IFS= read -r root; do
      [ -n "$root" ] || continue
      case "$root" in
        *[!A-Za-z0-9_./-]*) die "unsafe --modules-root '$root' in clickhouse-migrate" ;;
      esac
      shipped="$(image_run_sh "$BACKEND_IMAGE" \
        "for f in '$root'/*/clickhouse/migrations/V*.sql; do [ -f \"\$f\" ] || continue; basename \"\$f\"; done")" \
        || die "could not read clickhouse migrations from $BACKEND_IMAGE"
      while IFS= read -r file; do
        [ -n "$file" ] || continue
        version="${file#V}"
        version="${version%%__*}"
        if [ -n "${seen[$version]+x}" ]; then
          unset "seen[$version]"
        fi
      done <<<"$shipped"
    done <<<"$roots"
  fi
  [ "${#seen[@]}" -eq 0 ] || die "applied clickhouse migration(s) missing from $BACKEND_IMAGE: ${!seen[*]}"
}

# --- The actual state --------------------------------------------------------
#
# `--observe` is the only reader: it exports what this instance measures and
# changes nothing — no file, no container, no image pull (ADR-098 D3/D8).

# stack_snapshot_json — echo {service: {image, container}} for the containers
# the applied stack has, one-shots included (`-a`: an exited migrator is a fact
# too). A service with no container is absent, which reads as "not running".
stack_snapshot_json() {
  local services svc cid image rows=""
  services="$($COMPOSE ps -a --services 2>/dev/null | sort -u)"
  for svc in $services; do
    cid="$(newest_container "$svc")"
    [ -n "$cid" ] || continue
    image="$(docker inspect --format '{{.Config.Image}}' "$cid" 2>/dev/null || true)"
    rows="${rows}${svc}"$'\t'"${image}"$'\t'"${cid}"$'\n'
  done
  printf '%s' "$rows" | jq -Rs '
    [split("\n")[] | select(length > 0) | split("\t")
     | {key: .[0], value: {image: .[1], container: .[2]}}] | from_entries'
}

# deployed_release_id — echo the release this host runs, or nothing.
deployed_release_id() {
  [ -f "${INSTALL_DIR}/${DEPLOYED_FILE}" ] || return 0
  jq -r '.releaseId // ""' "${INSTALL_DIR}/${DEPLOYED_FILE}" 2>/dev/null || true
}

# observed_state_json LIVE_ENV_FILE — the document CI reads: what runs now, what
# the databases applied, the secret's key set, digest and per-key changes, and
# the release this host runs. LIVE_ENV_FILE is this run's rendering of the
# secret; the applied side is the install root's `.env`, which only `--apply`
# writes, so `--observe` reads it and never replaces it.
observed_state_json() {
  local live_env="$1" services postgres clickhouse keys release_id changes
  services="$(stack_snapshot_json)"
  postgres="$(postgres_applied_migrations_json)"
  clickhouse="$(clickhouse_applied_versions_json)"
  keys="$(secret_keys_json)" || die "the environment secret is not a JSON object"
  release_id="$(deployed_release_id)"
  changes="$(secret_value_changes_json "${INSTALL_DIR}/.env" "$live_env")" \
    || die "could not compare the secret with the one this host applied"
  jq -cn --arg environment "$ENVIRONMENT" --arg releaseId "$release_id" \
    --argjson services "$services" --argjson postgres "$postgres" \
    --argjson clickhouse "$clickhouse" --argjson secretKeys "$keys" \
    --arg secretDigest "$(secret_digest)" --argjson secretValueChanges "$changes" '
    {environment: $environment,
     releaseId: $releaseId,
     services: $services,
     migrations: {postgres: {applied: $postgres}, clickhouse: {applied: $clickhouse}},
     secretKeys: $secretKeys,
     secretDigest: $secretDigest,
     secretValueChanges: $secretValueChanges}'
}

# --- The release bundle ------------------------------------------------------
#
# A release is an immutable bundle identified by `releaseId`, the sha256 of the
# canonical `members.json` it carries (ADR-101 D3). CI writes it to
# `releases/<releaseId>/` in the release bucket; `--apply` fetches the file list,
# fetches what the list names, and refuses anything whose bytes do not hash to
# it. The member set is data, so a release can add a member without new scripts
# on this host.

# bundle_members DIR — the paths the bundle's file list names, one per line.
bundle_members() { jq -r '.files[]?.path' "$1/${BUNDLE_MEMBERS}"; }

# release_id_of_dir DIR — sha256 of the canonical file list (ADR-101 D3). This is
# exactly `sha256(canonicalJson(manifest))` from @devbie/deploy-stack: `jq -S -c`
# sorts keys and drops whitespace, and the trailing newline is not content.
release_id_of_dir() {
  [ -f "$1/${BUNDLE_MEMBERS}" ] || return 1
  jq -S -c . "$1/${BUNDLE_MEMBERS}" | tr -d '\n' | sha256_text
}

# bundle_generation_supported DIR — true when this host's scripts know the file
# list's format. A `false` here is not a refusal: it means the bundle was
# assembled by a newer CI than this host, and `--apply` hands the scripts over
# before verifying (ADR-101 D3).
bundle_generation_supported() {
  local schema
  [ -f "$1/${BUNDLE_MEMBERS}" ] || return 1
  schema="$(jq -r '.schemaVersion // 0' "$1/${BUNDLE_MEMBERS}" 2>/dev/null || echo 0)"
  [ "$schema" = "$BUNDLE_MEMBERS_SCHEMA_VERSION" ]
}

# verify_bundle_members DIR — die unless every member the file list names is
# present and hashes to what the list claims (ADR-101 D3). One digest per file,
# so a single edited member is caught by name.
verify_bundle_members() {
  local dir="$1" path expected actual
  while IFS=$'\t' read -r path expected; do
    [ -n "$path" ] || continue
    [ -f "${dir}/${path}" ] \
      || die "the release bundle is incomplete: ${path} is missing"
    actual="$(sha256_file "${dir}/${path}")"
    [ "$actual" = "$expected" ] \
      || die "${path} does not hash to the sha256 its ${BUNDLE_MEMBERS} claims; refusing to apply content nobody approved"
  done < <(jq -r '.files[]? | [.path, .sha256] | @tsv' "${dir}/${BUNDLE_MEMBERS}")
}

# fetch_release_bundle RELEASE_ID DEST — copy the file list, then everything it
# names, out of the release bucket. A member that is missing fails the run before
# anything on this host changes: the fetch is `apply`'s first step (ADR-098 D5).
fetch_release_bundle() {
  local release_id="$1" dest="$2" bucket member
  bucket="$(secret_value RELEASE_BUCKET)"
  [ -n "$bucket" ] \
    || die "the environment secret carries no RELEASE_BUCKET; release $release_id cannot be fetched"
  aws --region "$AWS_REGION" s3 cp --only-show-errors \
    "s3://${bucket}/${RELEASES_PREFIX}/${release_id}/${BUNDLE_MEMBERS}" "${dest}/${BUNDLE_MEMBERS}" >/dev/null \
    || die "could not fetch ${BUNDLE_MEMBERS} of release $release_id from s3://${bucket}/${RELEASES_PREFIX}/${release_id}/; the stack is untouched"
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    aws --region "$AWS_REGION" s3 cp --only-show-errors \
      "s3://${bucket}/${RELEASES_PREFIX}/${release_id}/${member}" "${dest}/${member}" >/dev/null \
      || die "could not fetch ${member} of release $release_id from s3://${bucket}/${RELEASES_PREFIX}/${release_id}/; the stack is untouched"
  done < <(bundle_members "$dest") || die "could not read the file list of release $release_id"
}

# validate_release_bundle RELEASE_ID DIR — the identity refusals (ADR-098 D4,
# ADR-101 D3): the schema version this host reads, the digest the file list
# hashes to, every member's own digest, and the environment the release was
# assembled for. Echoes nothing.
validate_release_bundle() {
  local release_id="$1" dir="$2" schema actual release_environment
  case "$release_id" in
    '' | *[!0-9a-f]*) die "invalid release id: $release_id (expected 64 lowercase hex characters)" ;;
  esac
  [ "${#release_id}" -eq 64 ] || die "invalid release id: $release_id (expected 64 lowercase hex characters)"
  [ -f "${dir}/${BUNDLE_MEMBERS}" ] \
    || die "release $release_id carries no ${BUNDLE_MEMBERS}; refusing to apply a bundle that cannot be verified"
  schema="$(jq -r '.schemaVersion // 0' "${dir}/${BUNDLE_MEMBERS}" 2>/dev/null)" \
    || die "${BUNDLE_MEMBERS} of $release_id is not valid JSON"
  [ "$schema" = "$BUNDLE_MEMBERS_SCHEMA_VERSION" ] \
    || die "release $release_id carries manifest schemaVersion $schema; this host reads $BUNDLE_MEMBERS_SCHEMA_VERSION (reason: host-generation)"
  actual="$(release_id_of_dir "$dir")" \
    || die "release $release_id carries no readable ${BUNDLE_MEMBERS}"
  [ "$actual" = "$release_id" ] \
    || die "the file list fetched for $release_id hashes to $actual; refusing to apply content nobody approved"
  verify_bundle_members "$dir"
  [ -f "${dir}/release.json" ] \
    || die "release $release_id carries no release.json; refusing to apply a bundle that cannot be verified"
  schema="$(jq -r '.schemaVersion // 0' "${dir}/release.json" 2>/dev/null)" \
    || die "release.json of $release_id is not valid JSON"
  [ "$schema" = "$RELEASE_SCHEMA_VERSION" ] \
    || die "release $release_id carries schemaVersion $schema; this instance reads $RELEASE_SCHEMA_VERSION"
  release_environment="$(jq -r '.environment // ""' "${dir}/release.json")"
  [ "$release_environment" = "$ENVIRONMENT" ] \
    || die "release $release_id was assembled for '${release_environment:-no environment}', this instance is $ENVIRONMENT"
}

# release_bundle_approval DIR — echo the approval object, or nothing when the
# release needs none. The host's `env.config.json` and the bundle's
# `release.json` both decide, so a bundle can tighten the policy but never relax
# it (ADR-098 D4). Approval is an external signal: the two environment variables
# are the record of who approved what.
release_bundle_approval() {
  local dir="$1" bundle_required required=false by ref
  bundle_required="$(jq -r 'if has("approvalRequired") then (.approvalRequired | tostring) else "" end' \
    "${dir}/release.json")"
  case "$bundle_required" in
    true | false) ;;
    *) die "release.json must carry approvalRequired as true or false; got: ${bundle_required:-nothing}" ;;
  esac
  if [ "$bundle_required" = true ] || [ "${HOST_APPROVAL_REQUIRED:-false}" = true ]; then
    required=true
  fi
  by="${DEPLOY_APPROVED_BY:-}"
  ref="${DEPLOY_APPROVAL_REF:-}"
  if [ "$required" = true ] && { [ -z "$by" ] || [ -z "$ref" ]; }; then
    die "this release requires approval: set DEPLOY_APPROVED_BY and DEPLOY_APPROVAL_REF for --apply"
  fi
  if [ -z "$by" ] && [ -z "$ref" ]; then
    return 0
  fi
  [ -n "$by" ] && [ -n "$ref" ] \
    || die "approval needs both DEPLOY_APPROVED_BY and DEPLOY_APPROVAL_REF"
  jq -cn --arg by "$by" --arg at "$(utc_now)" --arg ref "$ref" '{by: $by, at: $at, ref: $ref}'
}

# verify_env_keys_complete DIR — die unless the secret carries every key the
# bundle's `env.keys.json` declares. Compose interpolates a missing key as the
# empty string, so this is the only place that can turn "a key the release reads
# is absent" into a failure instead of a container that starts misconfigured.
verify_env_keys_complete() {
  local dir="$1" missing
  missing="$(jq -r --argjson secret "$(secret_keys_json)" '
    [.services // {} | to_entries[] | .value[]] | unique
    | map(select(. as $key | ($secret | index($key)) == null)) | join(", ")' "${dir}/env.keys.json")" \
    || die "could not read env.keys.json from the release bundle"
  [ -z "$missing" ] || die "the environment secret lacks key(s) this release declares: $missing"
}

# land_release_bundle DIR — replace the install root's artifacts with the
# bundle's members (the file list plus everything it names). Staged first, then
# moved into place, so no reader ever sees half a release; `--apply` is the only
# caller (ADR-098 D3/D5).
land_release_bundle() {
  local dir="$1" member members=()
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    members+=("$member")
  done < <(bundle_members "$dir")
  members+=("$BUNDLE_MEMBERS")
  for member in "${members[@]}"; do
    cp "${dir}/${member}" "${INSTALL_DIR}/.${member}.release" \
      || die "could not stage ${member} at the install root"
  done
  for member in "${members[@]}"; do
    mv -f "${INSTALL_DIR}/.${member}.release" "${INSTALL_DIR}/${member}" \
      || die "could not replace ${member} at the install root"
  done
}

# install_scripts_from_channel RELEASE_ID — carry this host's scripts to the
# generation the release expects, then re-exec the apply (ADR-101 D3).
#
# A host whose scripts predate the bundle cannot verify it, and refreshing them
# from inside the bundle would execute content the bundle has not authorized
# yet. The scripts therefore travel on a channel the host already trusts for
# exactly this question: `/<appName>/<environment>/release-id` says which release
# to converge to, and the release role — the principal writing it — writes
# `/<appName>/<environment>/host-scripts` next to it:
#
#   {"releaseId": "<bundle this generation belongs to>",
#    "s3Key": "host-scripts/<releaseId>.tar.gz", "sha256": "<digest of the tarball>"}
#
# The record must name the release being applied, and the tarball must hash to
# the digest the record carries; only then are the scripts installed and the
# same `--apply` re-executed by the new generation, which verifies the bundle
# as usual. Nothing about containers has happened at this point.
install_scripts_from_channel() {
  local release_id="$1" param record key digest stage tarball bucket member
  param="/${APP_NAME}/${ENVIRONMENT}/host-scripts"
  record="$(aws --region "$AWS_REGION" ssm get-parameter --name "$param" \
    --query 'Parameter.Value' --output text 2>/dev/null || true)"
  if [ -z "$record" ] || [ "$record" = "None" ]; then
    die "this host's scripts are older than release $release_id and $param carries no script record (reason: host-generation); replay the transition steps in the runbook, then apply again"
  fi
  [ "$(printf '%s' "$record" | jq -r '.releaseId // ""')" = "$release_id" ] \
    || die "$param records another release than $release_id (reason: host-generation); the transition steps in the runbook are the only way to move this host"
  key="$(printf '%s' "$record" | jq -r '.s3Key // ""')"
  digest="$(printf '%s' "$record" | jq -r '.sha256 // ""')"
  [ -n "$key" ] && [ -n "$digest" ] \
    || die "$param carries no s3Key/sha256 (reason: host-generation)"
  bucket="$(secret_value RELEASE_BUCKET)"
  [ -n "$bucket" ] || die "the environment secret carries no RELEASE_BUCKET"
  stage="$(mktemp -d "${TMPDIR:-/tmp}/host-scripts.XXXXXX")" \
    || die "cannot create a temporary directory for the host scripts"
  tarball="${stage}.tar.gz"
  aws --region "$AWS_REGION" s3 cp --only-show-errors "s3://${bucket}/${key}" "$tarball" >/dev/null \
    || die "$param names s3://${bucket}/${key}, which cannot be fetched (reason: host-generation)"
  [ "$(sha256_file "$tarball")" = "$digest" ] \
    || die "$key does not hash to the sha256 $param claims; refusing to run scripts nobody authorized"
  tar -xzf "$tarball" -C "$stage" \
    || die "$key is not a readable tar.gz (reason: host-generation)"
  for member in "$stage"/*.sh; do
    [ -e "$member" ] || continue
    install -m 0755 "$member" "${INSTALL_DIR}/scripts/$(basename "$member")" \
      || die "could not install $(basename "$member") into ${INSTALL_DIR}/scripts"
  done
  rm -rf "$stage" "$tarball"
  echo "[$(utc_now)] host scripts handed over from ${key} for release ${release_id}; re-executing the apply" >&2
  SCRIPTS_INSTALLED_FROM_CHANNEL=1 exec "${INSTALL_DIR}/scripts/deploy.sh" --apply "$release_id"
}

# install_scripts_from_bundle IMAGE — replace the host's own scripts with the ones the
# release image carries. The image is the single distribution channel (ADR-012),
# and the bundle holds content only, not code: without this step a corrected
# backup.sh or deploy.sh reaches nothing but a rebuilt host or a replayed user
# data, which is exactly the manual surgery ADR-098 set out to remove.
#
# Each file lands beside its target and is renamed into place, so the shell
# running this apply keeps reading its own inode instead of a half-written file;
# the new code takes effect on the next invocation. A script the image dropped
# is removed, because a distribution directory must not keep a reader nothing
# calls any more.
install_scripts_from_bundle() {
  local image="$1" target="${INSTALL_DIR}/scripts" stage cid src name base
  [ -n "$image" ] || die "no image to read the host scripts from"
  [ -d "$target" ] || die "no ${target} to refresh"
  stage="$(mktemp -d "${INSTALL_DIR}/.scripts-stage.XXXXXX")" \
    || die "could not stage the host scripts"
  cid="$(docker create "$image" true)" || die "could not read ${image}"
  if ! docker cp "${cid}:/deploy/scripts/." "$stage/" >/dev/null 2>&1; then
    docker rm -f "$cid" >/dev/null 2>&1 || true
    rm -rf "$stage"
    die "${image} carries no /deploy/scripts"
  fi
  docker rm -f "$cid" >/dev/null 2>&1 || true
  for src in "$target"/*.sh; do
    [ -e "$src" ] || continue
    base="$(basename "$src")"
    [ -e "${stage}/${base}" ] || rm -f "$src"
  done
  for src in "$stage"/*.sh; do
    [ -e "$src" ] || continue
    base="$(basename "$src")"
    install -m 0755 "$src" "${target}/.${base}.new" \
      || { rm -rf "$stage"; die "could not stage ${base}"; }
    mv -f "${target}/.${base}.new" "${target}/${base}" \
      || { rm -rf "$stage"; die "could not replace ${base}"; }
  done
  rm -rf "$stage"
  echo "host scripts refreshed from ${image}"
}

# print_release_manifest DIR RELEASE_ID — the human-readable summary an operator
# reads in the SSM output before convergence. The manifest is a projection of
# the bundle's compose file and env key surface (ADR-098 D1), so it never
# disagrees with what runs.
print_release_manifest() {
  jq -r --arg id "$2" '
    "=== release \($id) ===",
    "environment: \(.environment) (approvalRequired: \(.approvalRequired))",
    "images:",
    (if (.images | length) == 0 then "  none"
     else (.images[] | "  \(.service): \(.image)") end),
    "runtime images:",
    (if ((.runtimeImages // []) | length) == 0 then "  none"
     else (.runtimeImages[] | "  \(.name): \(.image)") end),
    "migrations:",
    "  postgres: \(if (.migrations.postgres | length) == 0 then "none" else (.migrations.postgres | join(", ")) end)",
    "  clickhouse: \(if (.migrations.clickhouse | length) == 0 then "none" else (.migrations.clickhouse | join(", ")) end)",
    "env keys: \(.env | length)"' "$1/release.json"
}

# --- The record of what ran --------------------------------------------------

# ps_snapshot — echo the stack's containers as a normalized JSON array
# [{service, name, id, image}]. `-a` is mandatory: one-shot migration and seed
# containers have already exited and plain `ps` would hide them.
ps_snapshot() {
  $COMPOSE ps -a --format json 2>/dev/null \
    | jq -cs 'flatten | map({service: (.Service // ""), name: (.Name // ""), id: (.ID // ""), image: (.Image // "")}) | sort_by(.service)' \
      2>/dev/null || echo '[]'
}

# release_apply_kind RELEASE_ID — how this apply relates to what runs now
# (ADR-098 D4, R114-08): `apply` for a new release, `replay` when it is the
# deployed one (the secret-rotation path), and `rollback` when the id was
# applied before and has since been superseded. The instance cannot order two
# bundles, so "applied before and not deployed now" is as precise as the fact
# gets; it is recorded instead of refused.
release_apply_kind() {
  local release_id="$1" current events="${INSTALL_DIR}/${EVENTS_FILE}"
  current="$(deployed_release_id)"
  if [ -z "$current" ]; then
    printf 'apply'
    return 0
  fi
  if [ "$current" = "$release_id" ]; then
    printf 'replay'
    return 0
  fi
  if [ -f "$events" ] && grep -qF "\"releaseId\":\"$release_id\"" "$events"; then
    printf 'rollback'
  else
    printf 'apply'
  fi
}

# deploy_report_json BEFORE AFTER — echo the containers this run actually
# replaced, judged by container identity and image reference
# [{service, container, from, to}]. A container that kept its id and image was
# left alone by compose and is not part of the report.
deploy_report_json() {
  jq -cn --argjson before "$1" --argjson after "$2" '
    ($before | map({key: .name, value: .}) | from_entries) as $old
    | [$after[]
       | . as $c
       | ($old[$c.name] // null) as $p
       | select($p == null or $p.id != $c.id or $p.image != $c.image)
       | {service: $c.service, container: $c.name, from: ($p.image // ""), to: $c.image}]
  '
}

# print_change_lines REPORT — one line per replaced container, or a single line
# saying nothing changed.
print_change_lines() {
  printf '%s' "$1" | jq -r '
    if length == 0 then "no service changes"
    else .[] | "\(.service) replaced: \(.from // "<none>") -> \(.to // "")"
    end'
}

# deploy_summary_json RELEASE_ID KIND REPORT SECRET_DIGEST — one compact JSON
# line for the pipeline's chat notification: which release ran, how it relates
# to the previous one, and the containers it replaced. Each entry carries why it
# was replaced: `image` when its image reference moved, `config` when the same
# image runs under a new environment or compose model (ADR-103 D7). The host
# names no change numbers — mapping them to the release's change list is the
# pipeline's job. The full manifest and report stay in the SSM output and the
# event log.
deploy_summary_json() {
  jq -cn --arg releaseId "$1" --arg kind "$2" --argjson report "$3" --arg secretDigest "$4" '
    {releaseId: $releaseId,
     kind: $kind,
     recreated: [$report[] | {service: .service,
                              cause: (if .from == .to then "config" else "image" end)}],
     secretDigest: $secretDigest}'
}

# write_deployed_state RELEASE_ID — rewrite the actual-state record after a
# convergence: per row the container, the digest it runs, when that container
# went live and which release put it there; plus the environment, the release,
# the time and the secret digest (ADR-098 D6). A row whose container is
# unchanged keeps its earlier timestamp and release, so the record answers
# "since when" per row rather than "when was this release applied". The
# replacement is atomic, so a reader never sees a half-written record.
write_deployed_state() {
  local release_id="$1" previous='{}' services at tmp
  if [ -f "${INSTALL_DIR}/${DEPLOYED_FILE}" ]; then
    previous="$(cat "${INSTALL_DIR}/${DEPLOYED_FILE}" 2>/dev/null)" || previous='{}'
    [ -n "$previous" ] || previous='{}'
  fi
  services="$(stack_snapshot_json)"
  at="$(utc_now)"
  tmp="$(mktemp "${INSTALL_DIR}/.${DEPLOYED_FILE}.XXXXXX")" \
    || die "cannot create a temporary file beside ${DEPLOYED_FILE}"
  if ! jq -n --arg environment "$ENVIRONMENT" --arg releaseId "$release_id" \
    --arg at "$at" --arg secretDigest "$(secret_digest)" \
    --argjson services "$services" --argjson previous "$previous" '
    ($previous.services // {}) as $old
    | {environment: $environment,
       releaseId: $releaseId,
       deployedAt: $at,
       secretDigest: $secretDigest,
       services: ($services
         | to_entries
         | map(. as $row
           | ($row.value.image // "") as $image
           | ($row.value.container // "") as $container
           | {key: $row.key,
              value: (if ($old[$row.key].container // "") == $container
                      then {container: $container,
                            image: $image,
                            deployedAt: ($old[$row.key].deployedAt // $at),
                            releaseId: ($old[$row.key].releaseId // $releaseId)}
                      else {container: $container, image: $image, deployedAt: $at, releaseId: $releaseId} end)})
         | from_entries)}' >"$tmp"; then
    rm -f "$tmp"
    die "could not write ${DEPLOYED_FILE}; the previous record was left untouched"
  fi
  chmod 644 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "${INSTALL_DIR}/${DEPLOYED_FILE}" || die "could not replace ${DEPLOYED_FILE}"
}

# record_deploy_event RELEASE_ID KIND REPORT APPROVAL — append one line to the
# shared event log at the install root. `releaseId` plus `kind` is what tells a
# replay from a rollback (R114-08); `approval` is present only when one was
# required or given. Append-only, so a reader never races a rewrite; a failed
# append warns instead of failing an already-converged deploy.
record_deploy_event() {
  local release_id="$1" kind="$2" report="$3" approval="$4"
  local file="${INSTALL_DIR}/${EVENTS_FILE}" line
  if [ -n "$approval" ]; then
    line="$(jq -cn --arg ts "$(utc_now)" --arg environment "${ENVIRONMENT:-}" \
      --arg releaseId "$release_id" --arg kind "$kind" --arg secretDigest "$(secret_digest)" \
      --argjson report "$report" --argjson approval "$approval" \
      '{ts: $ts, environment: $environment, releaseId: $releaseId, kind: $kind, secretDigest: $secretDigest, report: $report, approval: $approval}' \
      2>/dev/null)" || line=""
  else
    line="$(jq -cn --arg ts "$(utc_now)" --arg environment "${ENVIRONMENT:-}" \
      --arg releaseId "$release_id" --arg kind "$kind" --arg secretDigest "$(secret_digest)" \
      --argjson report "$report" \
      '{ts: $ts, environment: $environment, releaseId: $releaseId, kind: $kind, secretDigest: $secretDigest, report: $report}' \
      2>/dev/null)" || line=""
  fi
  if [ -z "$line" ]; then
    echo "WARNING: could not format the deploy event; $file not updated" >&2
    return 0
  fi
  printf '%s\n' "$line" >>"$file" || echo "WARNING: could not append to $file" >&2
}