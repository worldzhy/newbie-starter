#!/usr/bin/env bash
# Shared helpers for the instance-side deploy scripts. Sourced, never executed.
#
# The instance holds facts, not logic (devbie ADR-096 D4/D11): it exports its
# actual state, executes one approved plan and records the result. Rendering
# (`render`) and planning (`plan`) happen in CI, so no renderer, declaration or
# difference logic lives here (ADR-096 D5, ADR-097 D3).
#
#   env.config.json      environment identity, written once by the operator:
#                        {"region", "secretId", "appName", "environment"}
#   compose.yml          rendered release artifacts, staged at the install root
#   Caddyfile            by the release pipeline. The three names are
#   env.keys.json        ARTIFACT_PATHS in @devbie/deploy-stack (ADR-097 D6).
#   plans/<planId>.json  the approved plan this instance may execute
#   deployed.json        what runs now: per row the digest, when it went live and
#                        which plan put it there — written only by `--apply`
#   events.jsonl         append-only history — written only by `--apply`
#
# Schema examples use placeholders on purpose: no host literals may appear
# in framework files.

ENV_CONFIG_SCHEMA='{"region": "<aws-region>", "secretId": "<stack>/<env>/env", "appName": "<app name, e.g. myapp>", "environment": "<staging|production>"}'

# The plan contract is schemaVersion 1 (devbie ADR-094 D1, ADR-096 D6).
PLAN_SCHEMA_VERSION=1
PLANS_DIR="plans"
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
#
# The plan id is the sha256 of the canonical plan body (ADR-094 D1), so both
# sides must hash the same bytes: sorted keys, no whitespace, no trailing
# newline.

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# epoch_of_iso8601 TIMESTAMP — GNU date first, BSD date second.
epoch_of_iso8601() {
  if date -u -d "$1" +%s >/dev/null 2>&1; then
    date -u -d "$1" +%s
  else
    date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s
  fi
}

# iso8601_of_epoch EPOCH — GNU date first, BSD date second.
iso8601_of_epoch() {
  if date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ >/dev/null 2>&1; then
    date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
  else
    date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
  fi
}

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
# only compose interpolation input, because the shipped compose model inlines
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

# --- The compose model -------------------------------------------------------
#
# One rendered file per environment (ADR-096 D1): it carries `name:`, so the
# project name is a fact of the release, not of the host config. Interpolation
# reads an env file the caller rendered from the secret; `--env-file` replaces
# the implicit `.env`, so a read-only run can interpolate through a temporary
# file and leave the install root untouched.

# init_compose [ENV_FILE] — build the compose command every script shares.
init_compose() {
  local env_file="${1:-${INSTALL_DIR}/.env}"
  COMPOSE="docker compose --project-directory ${INSTALL_DIR} -f ${INSTALL_DIR}/compose.yml --env-file ${env_file}"
}

# desired_images — echo "service<TAB>image" for every service in the rendered
# model, i.e. the references this release wants running.
desired_images() {
  $COMPOSE config --format json 2>/dev/null \
    | jq -r '.services | to_entries[] | "\(.key)\t\(.value.image // "")"' 2>/dev/null || true
}

# desired_service_hashes — echo "service<TAB>hash" for every service in the
# rendered model. The hash is the value compose stores in the
# com.docker.compose.config-hash label of the container it created, because
# comparing the two is exactly the decision `up -d` makes. The model inlines
# each service's environment from the secret, so no env_file resolution happens
# in between and one call gives the same fact the label carries. A failure is
# fatal: a plan read as the approval basis must never be built on a partial
# model (ADR-094 D2).
desired_service_hashes() {
  local out rc
  out="$($COMPOSE config --hash '*' 2>/dev/null)"
  rc=$?
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | awk 'NF == 2 { print $1 "\t" $2 }'
}

# service_running SERVICE — true when the merged stack has SERVICE running.
service_running() {
  $COMPOSE ps --services --status running 2>/dev/null | grep -qx "$1"
}

# ecr_login — authenticate docker against the registry the release pulls from.
# The reference itself says where it lives; there is no registry key in the host
# config any more (ADR-096 D4). A failure warns instead of aborting: the images
# may already be local, and the pull below reports the real cause.
ecr_login() {
  local ref registry
  ref="$(desired_images | awk -F'\t' '$2 ~ /\.dkr\.ecr\./ { print $2; exit }')"
  [ -n "$ref" ] || return 0
  registry="${ref%@*}"
  registry="${registry%%/*}"
  if ! aws --region "$AWS_REGION" ecr get-login-password 2>/dev/null \
    | docker login --username AWS --password-stdin "$registry" >/dev/null 2>&1; then
    echo "WARNING: could not log in to $registry; continuing with the local images" >&2
  fi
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

# is_one_shot SERVICE — the same `*-migrate` / db-seed convention the plan uses;
# such a container is expected to exit, not run.
is_one_shot() {
  case "$1" in
    *-migrate | db-seed) return 0 ;;
  esac
  return 1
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
        # postgres-migrate, not an approval refusal, an expired plan, a tampered
        # plan or state drift (ADR-094 发现 3).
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
        echo "  4. plan and apply the release again once the cause is fixed"
        echo "do not drop or rewrite data to get past a guard; it is protecting existing rows."
      } >&2
    fi
    if [ "$clickhouse_recovery" -eq 1 ]; then
      {
        echo "--- recovery ---"
        echo "  1. docker compose logs clickhouse-migrate   # confirm the failing statement"
        echo "  2. select * from _clickhouse_schema_migrations order by version;"
        echo "  3. fix the migration in the backend image as a new forward V<version> file"
        echo "  4. plan and apply the release again once the fix is published"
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
# Pending migrations are a fact of the release, not of a repository checkout:
# the payload is read out of the image the plan deploys, and the applied set out
# of the databases (ADR-094 D5). A missing database is not "unknown": nothing
# has been applied there, so every shipped migration is pending.

# image_run_sh IMAGE SCRIPT — run a POSIX shell snippet inside IMAGE without a
# network. Used to read migration payloads out of the image, which is what the
# instance actually deploys (ADR-094 D5).
image_run_sh() {
  docker run --rm --network none --entrypoint sh "$1" -c "$2"
}

# backend_image — echo the reference the rendered model runs for `backend`, or
# nothing when the model declares no such row. Migration payloads come from this
# image because it is the one the release deploys.
backend_image() {
  desired_images | awk -F'\t' '$1 == "backend" { print $2; exit }'
}

# postgres_pending_migrations_json — echo the migration names in the backend
# image that are not applied in `_prisma_migrations`. Applied-but-modified
# migrations and applied migrations whose file disappeared abort the plan: the
# deployment would fail at the same point with a less specific message.
postgres_pending_migrations_json() {
  local applied shipped name checksum
  local -a pending=()
  local -A seen=()
  if service_running postgres; then
    # A database that has never been migrated has no table yet; the guard makes
    # that "nothing applied" instead of a psql error.
    applied="$(printf '%s\n' \
      "SELECT CASE WHEN to_regclass('_prisma_migrations') IS NULL THEN '' ELSE (SELECT coalesce(string_agg(migration_name || '|' || checksum, E'\\n' ORDER BY migration_name), '') FROM _prisma_migrations WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL) END;" \
      | $COMPOSE exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tA')" \
      || die "could not read _prisma_migrations from postgres"
  else
    echo "postgres is not running; every migration in the image counts as pending" >&2
    applied=""
  fi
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
    else
      pending+=("$name")
    fi
  done <<<"$shipped"
  [ "${#seen[@]}" -eq 0 ] || die "applied migration(s) missing from $BACKEND_IMAGE: ${!seen[*]}"
  if [ "${#pending[@]}" -eq 0 ]; then
    printf '[]'
  else
    printf '%s\n' "${pending[@]}" | jq -Rcs 'split("\n") | map(select(length > 0))'
  fi
}

# clickhouse_module_roots — echo the --modules-root values declared by the
# clickhouse-migrate row, so the plan scans exactly the trees the one-shot will
# scan.
clickhouse_module_roots() {
  $COMPOSE config --format json 2>/dev/null \
    | jq -r '.services["clickhouse-migrate"].command // []
             | if type == "array" then .[] else split(" ")[]
             end
             | select(startswith("--modules-root=")) | sub("^--modules-root="; "")'
}

# clickhouse_pending_migrations_json — echo the V<version> files in the backend
# image that `_clickhouse_schema_migrations` has not recorded. Hosts without a
# clickhouse-migrate row report an empty list.
clickhouse_pending_migrations_json() {
  if ! $COMPOSE config --services 2>/dev/null | grep -qx clickhouse-migrate; then
    printf '[]'
    return 0
  fi
  local roots root applied version file shipped has_table
  local -a pending=()
  local -A seen=()
  roots="$(clickhouse_module_roots)" || die "could not read the clickhouse-migrate command from the compose model"
  [ -n "$roots" ] || die "clickhouse-migrate declares no --modules-root; the plan cannot know which trees to scan"
  if service_running clickhouse; then
    has_table="$($COMPOSE exec -T clickhouse sh -c \
      'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --database "$CLICKHOUSE_DB" --query "EXISTS TABLE _clickhouse_schema_migrations"' \
      2>/dev/null | tr -d '[:space:]')" \
      || die "could not query clickhouse for _clickhouse_schema_migrations"
    if [ "$has_table" = "1" ]; then
      applied="$($COMPOSE exec -T clickhouse sh -c \
        'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --database "$CLICKHOUSE_DB" --query "SELECT version FROM _clickhouse_schema_migrations ORDER BY version"' \
        2>/dev/null)" \
        || die "could not read _clickhouse_schema_migrations from clickhouse"
    else
      applied=""
    fi
  else
    echo "clickhouse is not running; every migration in the image counts as pending" >&2
    applied=""
  fi
  while IFS= read -r version; do
    version="$(printf '%s' "$version" | tr -d '\r')"
    [ -n "$version" ] || continue
    seen["$version"]=1
  done <<<"$applied"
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
      [ -n "$version" ] || continue
      if [ -n "${seen[$version]+x}" ]; then
        unset "seen[$version]"
      else
        pending+=("$version")
      fi
    done <<<"$shipped"
  done <<<"$roots"
  [ "${#seen[@]}" -eq 0 ] || die "applied clickhouse migration(s) missing from $BACKEND_IMAGE: ${!seen[*]}"
  if [ "${#pending[@]}" -eq 0 ]; then
    printf '[]'
  else
    printf '%s\n' "${pending[@]}" | jq -Rcs 'split("\n") | map(select(length > 0)) | unique | sort'
  fi
}

# --- The actual state --------------------------------------------------------
#
# `--observe` is the only reader: it exports the four facts CI needs to plan
# (ADR-096 D11 step 3). Nothing here writes a file, starts a container or
# changes the stack.

# stack_facts_json — echo what this instance measures:
#   expected    service -> config hash the shipped compose.yml resolves to
#   images      service -> Config.Image of its newest container
#   hashes      service -> com.docker.compose.config-hash of that container
#   containers  service -> that container's id
# A service with no container is absent from images/hashes/containers, which is
# what tells the plan "create". One-shot containers count: `up -d` sees them too,
# and a service another pipeline's release left behind shows up here.
stack_facts_json() {
  local expected services svc cid image hash rows=""
  expected="$(desired_service_hashes)" || die "the compose model is unavailable (config --hash)"
  [ -n "$expected" ] || die "compose.yml declares no services"
  services="$($COMPOSE ps -a --services 2>/dev/null | sort -u)"
  for svc in $services; do
    cid="$(newest_container "$svc")"
    [ -n "$cid" ] || continue
    image="$(docker inspect --format '{{.Config.Image}}' "$cid" 2>/dev/null || true)"
    hash="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$cid" 2>/dev/null || true)"
    [ "$hash" = "<no value>" ] && hash=""
    rows="${rows}${svc}"$'\t'"${image}"$'\t'"${hash}"$'\t'"${cid}"$'\n'
  done
  printf '%s' "$rows" | jq -Rs --arg expected "$expected" '
    [split("\n")[] | select(length > 0) | split("\t")
     | {service: .[0], image: .[1], hash: .[2], container: .[3]}] as $rows
    | ($expected
       | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]})
       | from_entries) as $model
    | {expected: $model,
       images: ($rows | map({key: .service, value: .image}) | from_entries),
       hashes: ($rows | map({key: .service, value: .hash}) | from_entries),
       containers: ($rows | map({key: .service, value: .container}) | from_entries)}'
}

# observed_state_json — assemble the ObservedState document `planRelease`
# consumes (@devbie/deploy-stack): images, config hashes, the hashes the shipped
# artifacts resolve to, pending migrations and the secret's key set.
observed_state_json() {
  local facts postgres clickhouse keys
  facts="$(stack_facts_json)"
  postgres="$(postgres_pending_migrations_json)"
  clickhouse="$(clickhouse_pending_migrations_json)"
  keys="$(printf '%s' "$ENV_SECRET_JSON" | jq -c 'keys | sort')" \
    || die "the environment secret is not a JSON object"
  jq -cn --argjson facts "$facts" --argjson postgres "$postgres" \
    --argjson clickhouse "$clickhouse" --argjson keys "$keys" '
    {images: $facts.images,
     configHashes: $facts.hashes,
     expectedConfigHashes: $facts.expected,
     migrations: {postgres: $postgres, clickhouse: $clickhouse},
     secretKeys: $keys}'
}

# --- The approved plan -------------------------------------------------------
#
# The plan is content-addressed: `planId` is the sha256 of the canonical body
# without its own `planId` field, so any reader recomputes it with
# `jq -S -c "del(.planId)" <plan> | tr -d "\n" | sha256sum` (ADR-094 D1).
# `apply` decides whether a plan may run; computing one is CI's job (ADR-096
# D11, ADR-097 D3).

plan_file_for_id() { printf '%s/%s/%s.json' "$INSTALL_DIR" "$PLANS_DIR" "$1"; }

# plan_body_of_file FILE — canonical JSON of the plan without its own id.
plan_body_of_file() { jq -S -c 'del(.planId)' "$1"; }

# plan_id_of_file FILE — recompute the plan id from its bytes.
plan_id_of_file() {
  local body
  body="$(plan_body_of_file "$1")" || return 1
  printf '%s' "$body" | tr -d '\n' | sha256_text
}

# plan_is_expired FILE — 0 expired, 1 still valid, 2 unreadable.
plan_is_expired() {
  local expires
  expires="$(jq -r '.expiresAt // ""' "$1" 2>/dev/null)" || return 2
  [ -n "$expires" ] || return 2
  [ "$(epoch_of_iso8601 "$(utc_now)")" -lt "$(epoch_of_iso8601 "$expires")" ] && return 1
  return 0
}

# plan_is_executed PLAN_ID — true when the event log already records this
# planId; a plan is single-use (ADR-094 D2).
plan_is_executed() {
  local file="${INSTALL_DIR}/${EVENTS_FILE}"
  [ -f "$file" ] || return 1
  grep -qF "\"planId\":\"$1\"" "$file"
}

# validate_release_plan PLAN_ID — die unless the approved plan exists, still
# hashes to its id, targets this environment, has not expired and was never
# executed. Echoes the plan file path. The drift and artifact checks need the
# running stack and stay in deploy.sh.
validate_release_plan() {
  local plan_id="$1" plan_file expired=0 planned_env
  case "$plan_id" in
    '' | *[!0-9a-f]*) die "invalid plan id: $plan_id (expected 64 lowercase hex characters)" ;;
  esac
  [ "${#plan_id}" -eq 64 ] || die "invalid plan id: $plan_id (expected 64 lowercase hex characters)"
  plan_file="$(plan_file_for_id "$plan_id")"
  [ -f "$plan_file" ] || die "approved plan not found: $plan_file; the release stages it before apply"
  [ "$(jq -r '.schemaVersion // 0' "$plan_file")" = "$PLAN_SCHEMA_VERSION" ] \
    || die "plan $plan_file has no supported schemaVersion"
  [ "$(plan_id_of_file "$plan_file")" = "$plan_id" ] \
    || die "plan $plan_file does not match its id $plan_id; the file changed after approval"
  planned_env="$(jq -r '.environment // ""' "$plan_file")"
  [ "$planned_env" = "$ENVIRONMENT" ] \
    || die "plan $plan_id was planned for '${planned_env:-no environment}', this instance is $ENVIRONMENT"
  plan_is_expired "$plan_file" || expired=$?
  case "$expired" in
    0) die "plan $plan_id expired at $(jq -r '.expiresAt' "$plan_file"); plan and approve the release again" ;;
    1) ;;
    *) die "plan $plan_id has no readable expiresAt" ;;
  esac
  if plan_is_executed "$plan_id"; then
    die "plan $plan_id was already applied; a new release plans again"
  fi
  printf '%s' "$plan_file"
}

# release_plan_approval PLAN_FILE — echo the approval object, or nothing when
# the plan does not require one. The plan carries `approvalRequired` because it
# was decided where the environment identity and the migrations were known
# (ADR-094 D2, ADR-096 D6); the instance only enforces what the document says.
release_plan_approval() {
  local plan_file="$1" required by ref
  jq -e 'has("approvalRequired")' "$plan_file" >/dev/null 2>&1 \
    || die "plan $plan_file carries no approvalRequired; it cannot decide whether it may run"
  required="$(jq -r '.approvalRequired' "$plan_file")"
  case "$required" in
    true | false) ;;
    *) die "approvalRequired in $plan_file must be true or false; got: $required" ;;
  esac
  by="${DEPLOY_APPROVED_BY:-}"
  ref="${DEPLOY_APPROVAL_REF:-}"
  if [ "$required" = true ] && { [ -z "$by" ] || [ -z "$ref" ]; }; then
    die "this plan requires approval: set DEPLOY_APPROVED_BY and DEPLOY_APPROVAL_REF for --apply"
  fi
  if [ -z "$by" ] && [ -z "$ref" ]; then
    return 0
  fi
  [ -n "$by" ] && [ -n "$ref" ] \
    || die "approval needs both DEPLOY_APPROVED_BY and DEPLOY_APPROVAL_REF"
  jq -cn --arg by "$by" --arg at "$(utc_now)" --arg ref "$ref" '{by: $by, at: $at, ref: $ref}'
}

# artifact_drift PLAN_FILE — echo the rendered artifacts whose bytes differ from
# the approved plan, space separated ('<path>' or '<path>(missing)'). The plan
# is approved together with the artifacts it names, so executing a different
# set would make the approval formal (ADR-096 D5/D6).
artifact_drift() {
  local plan_file="$1" path expected actual drift=""
  while IFS=$'\t' read -r path expected; do
    [ -n "$path" ] || continue
    if [ ! -f "${INSTALL_DIR}/${path}" ]; then
      drift="$drift ${path}(missing)"
      continue
    fi
    actual="$(sha256_file "${INSTALL_DIR}/${path}")"
    [ "$actual" = "$expected" ] || drift="$drift ${path}"
  done < <(jq -r '.artifacts.files[] | "\(.path)\t\(.sha256)"' "$plan_file")
  printf '%s' "$drift"
}

# drift_fields PLAN_JSON FACTS_JSON MIGRATIONS_JSON — echo the fact groups whose
# current value no longer matches what the plan was computed against, space
# separated. The instance cannot re-plan, but every fact the plan claims about
# the past is readable here: the image each row started from, whether a row was
# absent or carried another container definition, and the pending migrations.
# A container that appeared or vanished on an unplanned row counts as `services`
# drift (ADR-096 D6: refuse a plan the instance no longer recognises).
drift_fields() {
  jq -nr --argjson plan "$1" --argjson facts "$2" --argjson migrations "$3" '
    ($plan.services | map({key: .service, value: .action}) | from_entries) as $actions
    | ($plan.images | map({key: .service, value: .from}) | from_entries) as $froms
    | ($facts.expected // {}) as $expected
    | ($facts.hashes // {}) as $hashes
    | ($facts.images // {}) as $images
    | [$froms | to_entries[]
       | select((($images[.key] // "") != (.value // "")))
       | .key] as $image_drift
    | [$actions | to_entries[]
       | .key as $svc
       | if .value == "create" then (if $hashes[$svc] != null then $svc else empty end)
         elif .value == "recreate" then
           (if $hashes[$svc] == null or $hashes[$svc] == $expected[$svc] then $svc else empty end)
         elif .value == "remove" then (if $hashes[$svc] == null then $svc else empty end)
         else empty end] as $action_drift
    | [$expected | keys[] | select($actions[.] == null) | . as $svc
       | select($hashes[$svc] == null or $hashes[$svc] != $expected[$svc])
       | $svc] as $steady_drift
    | [$hashes | keys[] | select($expected[.] == null and $actions[.] != "remove")
       | .] as $orphan_drift
    | (if ($plan.migrations.postgres | sort) != ($migrations.postgres | sort)
         or ($plan.migrations.clickhouse | sort) != ($migrations.clickhouse | sort)
       then ["migrations"] else [] end) as $migration_drift
    | [ (if ($image_drift | length) > 0 then "images" else empty end),
        (if (($action_drift | length) + ($steady_drift | length) + ($orphan_drift | length)) > 0
         then "services" else empty end),
        $migration_drift[]
      ] | join(" ")'
}

# print_release_plan PLAN — human-readable summary of the approved plan. The
# planId stays the machine-readable identifier; this line set is what a person
# reads in the SSM output before the convergence runs.
print_release_plan() {
  printf '%s' "$1" | jq -r --arg id "$(printf '%s' "$1" | jq -r '.planId')" '
    "=== release plan \($id) ===",
    "environment: \(.environment) (approvalRequired: \(.approvalRequired))",
    "expires: \(.expiresAt)",
    "artifacts: \(.artifacts.digest)",
    "images:",
    (if (.images | length) == 0 then "  none"
     else (.images[] | "  \(.service): \(.from // "<none>") -> \(.to)") end),
    "services:",
    (if (.services | length) == 0 then "  none"
     else (.services[] | "  \(.service): \(.action)") end),
    "migrations:",
    "  postgres: \(if (.migrations.postgres | length) == 0 then "none" else (.migrations.postgres | join(", ")) end)",
    "  clickhouse: \(if (.migrations.clickhouse | length) == 0 then "none" else (.migrations.clickhouse | join(", ")) end)",
    "env:",
    (if (.env | length) == 0 then "  none"
     else (.env[] | "  \(.key): \(if (.services | length) == 0 then "no service" else (.services | join(", ")) end)") end)'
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

# print_change_lines CHANGES — render a plan or report array as one line per
# entry, or a single line saying nothing changed.
print_change_lines() {
  printf '%s' "$1" | jq -r '
    if length == 0 then "no service changes"
    else .[] | "\(.service) \(.action // "recreated"): \(.from // "<none>") -> \(.to // "")"
    end'
}

# deploy_summary_json PLAN PLAN_ID REPORT — echo one compact JSON line for chat
# notifications: the planId, the counts a reader decides on, and the services
# this run actually replaced. The full plan and report stay in `events.jsonl`
# and the SSM output; a notification that forwarded the whole plan drowned those
# three facts in the per-key env listing (ADR-094 amendment B).
deploy_summary_json() {
  jq -cn --argjson plan "$1" --arg planId "$2" --argjson report "$3" '
    {planId: $planId,
     images: ($plan.images | length),
     recreated: [$report[].service],
     migrations: {postgres: ($plan.migrations.postgres | length),
                  clickhouse: ($plan.migrations.clickhouse | length)},
     envKeys: ($plan.env | length)}'
}

# write_deployed_state PLAN_FILE — rewrite the actual-state record after a
# convergence: every row of the model with the digest it now runs, when that
# digest went live and which plan put it there (ADR-096 D4). A row whose digest
# did not change keeps its earlier timestamp and planId, so the record answers
# "since when" per row rather than "when was this plan applied". The replacement
# is atomic, so a reader never sees a half-written record.
write_deployed_state() {
  local plan_file="$1" previous='{}' facts at plan_id tmp
  if [ -f "${INSTALL_DIR}/${DEPLOYED_FILE}" ]; then
    previous="$(cat "${INSTALL_DIR}/${DEPLOYED_FILE}" 2>/dev/null)" || previous='{}'
    [ -n "$previous" ] || previous='{}'
  fi
  facts="$(stack_facts_json)"
  at="$(utc_now)"
  plan_id="$(jq -r '.planId' "$plan_file")"
  tmp="$(mktemp "${INSTALL_DIR}/.${DEPLOYED_FILE}.XXXXXX")" \
    || die "cannot create a temporary file beside ${DEPLOYED_FILE}"
  if ! jq -n --arg environment "$ENVIRONMENT" --arg planId "$plan_id" --arg at "$at" \
    --arg artifacts "$(jq -r '.artifacts.digest' "$plan_file")" \
    --argjson facts "$facts" --argjson previous "$previous" '
    ($previous.services // {}) as $old
    | ($facts.expected | keys) as $model
    | {environment: $environment,
       planId: $planId,
       deployedAt: $at,
       artifacts: $artifacts,
       services: ($model
         | map(. as $svc
           | ($facts.images[$svc] // "") as $image
           | {key: $svc,
              value: (if ($old[$svc].image // "") == $image
                      then {image: $image,
                            deployedAt: ($old[$svc].deployedAt // $at),
                            planId: ($old[$svc].planId // $planId)}
                      else {image: $image, deployedAt: $at, planId: $planId} end)})
         | from_entries)}' >"$tmp"; then
    rm -f "$tmp"
    die "could not write ${DEPLOYED_FILE}; the previous record was left untouched"
  fi
  chmod 644 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "${INSTALL_DIR}/${DEPLOYED_FILE}" || die "could not replace ${DEPLOYED_FILE}"
}

# record_deploy_event PLAN REPORT APPROVAL PLAN_ID — append one line to the
# shared event log at the install root. `planId` makes a plan single-use
# (ADR-094), and `approval` is present only when the plan required or received
# one. Append-only, so a reader never races a rewrite; a failed append warns
# instead of failing an already-converged deploy.
record_deploy_event() {
  local plan="$1" report="$2" approval="$3" plan_id="$4"
  local file="${INSTALL_DIR}/${EVENTS_FILE}" line
  if [ -n "$approval" ]; then
    line="$(jq -cn --arg ts "$(utc_now)" --arg environment "${ENVIRONMENT:-}" --arg planId "$plan_id" \
      --argjson plan "$plan" --argjson report "$report" --argjson approval "$approval" \
      '{ts: $ts, environment: $environment, planId: $planId, plan: $plan, report: $report, approval: $approval}' \
      2>/dev/null)" || line=""
  else
    line="$(jq -cn --arg ts "$(utc_now)" --arg environment "${ENVIRONMENT:-}" --arg planId "$plan_id" \
      --argjson plan "$plan" --argjson report "$report" \
      '{ts: $ts, environment: $environment, planId: $planId, plan: $plan, report: $report}' 2>/dev/null)" || line=""
  fi
  if [ -z "$line" ]; then
    echo "WARNING: could not format the deploy event; $file not updated" >&2
    return 0
  fi
  printf '%s\n' "$line" >>"$file" || echo "WARNING: could not append to $file" >&2
}