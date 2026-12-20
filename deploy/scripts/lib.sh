#!/usr/bin/env bash
# Shared helpers for the deploy scripts. Sourced, never executed.
#
# Host config contract (ADR-006 C1): two host-owned JSON files live at the
# install root, created once by the operator and never overwritten by
# template sync. Framework scripts read them and fail fast on anything missing:
#
#   deploy.config.json  {"region", "backendImageTag", "webScannerImageTag", "penetrationRunnerImageTag", "frontendImageTag", "ecrRepositoryPrefix", "appName"}
#   env.config.json     {"region", "secretId", "siteDomain", "acmeEmail", "approvalRequired"}
#
# The four image keys hold complete image references (`<repo>@sha256:<digest>`
# once a real release has run, a tag on a freshly seeded host; ADR-092 D3).
# deploy.sh is their only writer (ADR-080 write wing): it records the release it
# just converged to, so the host keeps a record of what is deployed. A host that
# declares no service for a key leaves it unset.
#
# Schema examples use placeholders on purpose: no host literals may appear
# in framework files.

DEPLOY_CONFIG_SCHEMA='{"region": "<aws-region>", "backendImageTag": "<registry>/<app>-backend@sha256:<digest>", "webScannerImageTag": "<registry>/<app>-web-scanner@sha256:<digest>", "penetrationRunnerImageTag": "<registry>/<app>-penetration-runner@sha256:<digest>", "frontendImageTag": "<registry>/<app>-frontend@sha256:<digest>", "ecrRepositoryPrefix": "<account>.dkr.ecr.<region>.amazonaws.com", "appName": "<app name, e.g. myapp>"}'
ENV_CONFIG_SCHEMA='{"region": "<aws-region>", "secretId": "<stack>/<env>/env", "siteDomain": "<public domain>", "acmeEmail": "<letsencrypt contact>", "approvalRequired": true}'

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

# is_digest_ref REF — true when REF pins its repository by digest
# (<repo>@sha256:<64 hex>), the only shape a release may inject (ADR-092 D3).
is_digest_ref() { printf '%s' "$1" | grep -Eq '@sha256:[0-9a-f]{64}$'; }

# resolve_image_tags CONFIG — export the four complete image references compose
# interpolates (BACKEND_IMAGE, WEB_SCANNER_IMAGE, PENETRATION_RUNNER_IMAGE,
# FRONTEND_IMAGE). Each service resolves only through its own key: there is no
# shared reference and no fallback to another service's value, so a missing key
# fails here instead of deploying a plausible-looking but wrong image. An
# injected <SERVICE>_IMAGE_TAG wins over the config value (ADR-080 C1) and must
# be a digest reference: a mutable tag on the release path is exactly what
# ADR-092 D3 closes. A config value that is still a tag is legitimate only
# between first boot and the first real release, so it warns instead of failing.
# The prefix, app name and tag are no longer assembled here (ADR-008 amendment):
# a tag and a digest are the same thing to compose — one opaque reference.
resolve_image_tags() {
  local config="$1" i config_key env_key value
  local -a config_keys=(backendImageTag webScannerImageTag penetrationRunnerImageTag frontendImageTag)
  local -a env_keys=(BACKEND_IMAGE_TAG WEB_SCANNER_IMAGE_TAG PENETRATION_RUNNER_IMAGE_TAG FRONTEND_IMAGE_TAG)
  # backend and frontend carry framework services; the sidecar keys are only
  # required from hosts whose compose model declares those services.
  local -a required=(1 0 0 1)
  local -a values=()
  for i in 0 1 2 3; do
    config_key="${config_keys[$i]}"
    env_key="${env_keys[$i]}"
    value="${!env_key:-}"
    if [ -n "$value" ]; then
      is_digest_ref "$value" || die "$env_key must be a digest reference (<repo>@sha256:<64 hex>), got: $value"
    else
      value="$(json_val "$config" "$config_key")"
      if [ -n "$value" ] && ! is_digest_ref "$value"; then
        echo "WARNING: $config_key in $config is not a digest reference ($value); converging to it until a release writes one" >&2
      fi
    fi
    if [ -z "$value" ] && [ "${required[$i]}" = 1 ]; then
      die "$config_key is empty in $config and no $env_key was injected"
    fi
    values+=("$value")
  done
  BACKEND_IMAGE="${values[0]}"
  WEB_SCANNER_IMAGE="${values[1]}"
  PENETRATION_RUNNER_IMAGE="${values[2]}"
  FRONTEND_IMAGE="${values[3]}"
  export BACKEND_IMAGE WEB_SCANNER_IMAGE PENETRATION_RUNNER_IMAGE FRONTEND_IMAGE
}

# pending_image_writes — echo "key<TAB>reference" for every service whose
# override arrived on this run. That set is the whole write scope (ADR-080 write
# wing): the side that released records what it released, and a manual run that
# injected nothing records nothing.
pending_image_writes() {
  if [ -n "${BACKEND_IMAGE_TAG:-}" ]; then printf 'backendImageTag\t%s\n' "$BACKEND_IMAGE"; fi
  if [ -n "${WEB_SCANNER_IMAGE_TAG:-}" ]; then printf 'webScannerImageTag\t%s\n' "$WEB_SCANNER_IMAGE"; fi
  if [ -n "${PENETRATION_RUNNER_IMAGE_TAG:-}" ]; then
    printf 'penetrationRunnerImageTag\t%s\n' "$PENETRATION_RUNNER_IMAGE"
  fi
  if [ -n "${FRONTEND_IMAGE_TAG:-}" ]; then printf 'frontendImageTag\t%s\n' "$FRONTEND_IMAGE"; fi
}

# config_mode FILE — permission bits to restore after an atomic rewrite.
config_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || echo 600; }

# write_image_tags CONFIG KEY REFERENCE... — record this release's references in
# the host config (ADR-080 write wing, ADR-092 D3). Every listed key is set;
# every other key keeps its exact value. The replacement is atomic (temporary
# file in the same directory + mv), so a failed write never leaves a half-written
# config behind. Old and new values are printed for the deploy log.
write_image_tags() {
  local config="$1"; shift
  local key value old mode tmp filter="."
  [ "$#" -gt 0 ] || return 0
  local -a jq_args=()
  while [ "$#" -gt 0 ]; do
    key="$1" value="$2"; shift 2
    old="$(json_val "$config" "$key")"
    if [ "$old" = "$value" ]; then
      echo "image reference unchanged: $key"
    else
      echo "image reference written: $key: ${old:-<unset>} -> $value"
    fi
    jq_args+=(--arg "v_$key" "$value")
    filter="$filter | .[\"$key\"] = \$v_$key"
  done
  mode="$(config_mode "$config")"
  tmp="$(mktemp "${config}.XXXXXX")" || die "cannot create a temporary file beside $config"
  if ! jq "${jq_args[@]}" "$filter" "$config" >"$tmp"; then
    rm -f "$tmp"
    die "failed to rewrite $config; it was left untouched"
  fi
  chmod "$mode" "$tmp"
  mv "$tmp" "$config"
}

# compose.application.yml zone markers (ADR-032): the block between them is
# repository-managed orchestration, refreshed from the image on every deploy;
# everything outside is instance-private and only seeded once. Markers live
# inside the `services:` mapping, so matching tolerates leading indentation.
APP_BLOCK_START='# @@newbie-framework-start'
APP_BLOCK_END='# @@newbie-framework-end'

marker_re() { printf '^[[:space:]]*%s[[:space:]]*$' "$1"; }

has_marker() { grep -qE "$(marker_re "$1")" "$2"; }

# install_compose_application IMAGE_COPY HOST_COPY — converge the host's
# compose.application.yml with the image's copy per ADR-032:
#   - host file absent          → seed the whole file (first install);
#   - image copy lacks markers  → die (framework defect; fail closed so a
#                                 silent no-op cannot reintroduce drift);
#   - host copy lacks markers   → pre-ADR-032 install: back up to
#                                 .pre-framework-block and replace wholesale
#                                 (operator edits merge back by hand);
#   - host copy has one marker  → die (ambiguous state, never guessed at);
#   - both carry markers        → splice the image's framework block into the
#                                 host file, leaving instance-private content
#                                 outside the markers untouched.
install_compose_application() {
  local image_file="$1" host_file="$2"
  if [ ! -f "$host_file" ]; then
    cp "$image_file" "$host_file"
    return
  fi
  if ! has_marker "$APP_BLOCK_START" "$image_file" || ! has_marker "$APP_BLOCK_END" "$image_file"; then
    die "image compose.application.yml is missing the @@newbie-framework markers"
  fi
  local host_missing_start=0 host_missing_end=0
  has_marker "$APP_BLOCK_START" "$host_file" || host_missing_start=1
  has_marker "$APP_BLOCK_END" "$host_file" || host_missing_end=1
  if [ "$host_missing_start" -eq 1 ] && [ "$host_missing_end" -eq 1 ]; then
    cp "$host_file" "${host_file}.pre-framework-block"
    cp "$image_file" "$host_file"
    return
  fi
  if [ "$host_missing_start" -ne "$host_missing_end" ]; then
    die "host compose.application.yml carries only one @@newbie-framework marker; merge ${host_file} by hand"
  fi
  local block_file tmp_file
  block_file="$(mktemp)"
  tmp_file="$(mktemp)"
  sed -n "/$(marker_re "$APP_BLOCK_START")/,/$(marker_re "$APP_BLOCK_END")/p" "$image_file" >"$block_file"
  [ -s "$block_file" ] || die "image compose.application.yml has a malformed @@newbie-framework block"
  awk -v block="$block_file" \
    -v "start_re=$(marker_re "$APP_BLOCK_START")" \
    -v "end_re=$(marker_re "$APP_BLOCK_END")" '
    $0 ~ start_re {
      while ((getline line < block) > 0) print line
      close(block)
      inblock = 1
      next
    }
    inblock && $0 ~ end_re { inblock = 0; next }
    inblock { next }
    { print }
  ' "$host_file" >"$tmp_file"
  # cat-preserves the inode out of habit (bind-mount single files read by
  # inode); compose files are host-CLI inputs, so this is belt and braces.
  cat "$tmp_file" >"$host_file"
  rm -f "$tmp_file" "$block_file"
}

# extract_deploy_assets BACKEND_IMAGE INSTALL_DIR — copy the deploy/ payload
# (compose layers, Caddy template, scripts) out of the backend image into the
# install root. The image is the single source of truth; the host never
# clones the repository. Framework files are refreshed on every call;
# compose.application.yml converges per the two-zone contract (ADR-032). cp
# goes through a temp dir so a failed extraction never leaves partial files.
extract_deploy_assets() {
  local image="$1" install_dir="$2" cid
  cid="$(docker create "$image" true)"
  trap "docker rm -f '$cid' >/dev/null 2>&1 || true" EXIT
  rm -rf "${install_dir}/.deploy-new"
  mkdir -p "${install_dir}/.deploy-new"
  docker cp "${cid}:/deploy/." "${install_dir}/.deploy-new/"
  cp "${install_dir}/.deploy-new/compose.framework.yml" "${install_dir}/compose.framework.yml"
  # compose.datastores.yml belongs to the host (ADR-093): the image carries no
  # copy, and an existing file is never overwritten. compose.modules.yml retired
  # with the same ADR, so it is no longer extracted either.
  install_compose_application "${install_dir}/.deploy-new/compose.application.yml" \
    "${install_dir}/compose.application.yml"
  cp "${install_dir}/.deploy-new/Caddyfile.tmpl" "${install_dir}/Caddyfile.tmpl"
  rm -rf "${install_dir}/scripts"
  cp -R "${install_dir}/.deploy-new/scripts" "${install_dir}/scripts"
  chmod 0755 "${install_dir}/scripts/"*.sh
  rm -rf "${install_dir}/.deploy-new"
  docker rm -f "$cid" >/dev/null
  trap - EXIT
}

# --- Deployment readiness and failure diagnostics (ADR-047) ---
#
# `docker compose up -d` returning 0 only proves the containers were created;
# it says nothing about whether they came up. These helpers turn the exit code
# into an actual readiness judgement and make a failure explain itself instead
# of leaving a bare exit status behind.

# container_probe CONTAINER_ID — echo "<state> <health|none> <exit code>".
container_probe() {
  docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}}' \
    "$1" 2>/dev/null || echo "missing none 0"
}

# is_one_shot SERVICE — the same `*-migrate` / db-seed convention deploy.sh
# uses to discover migrators; such a container is expected to exit, not run.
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

# --- Deployment plumbing never reaches a container (ADR-093 D4/D5) ---
#
# The four image references, the ECR prefix, the app name and the AWS region are
# interpolation inputs for compose: the entry script exports them out of
# deploy.config.json and nothing writes them to a file. They are not application
# config, so a container that carries one is reading a file or an env list it
# should not — and would be recreated by an unrelated release. The check runs
# after convergence because only the running containers show what actually got
# through; it lives here rather than in `doctor`, which cannot see the host's
# containers (ADR-093 addendum: check placement).

PLUMBING_ENV_KEYS="BACKEND_IMAGE WEB_SCANNER_IMAGE PENETRATION_RUNNER_IMAGE FRONTEND_IMAGE ECR_REPOSITORY_PREFIX APP_NAME AWS_REGION"

# container_env_keys CONTAINER_ID — echo one "KEY" per environment variable.
container_env_keys() {
  docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null | cut -d= -f1
}

# assert_no_plumbing_env SERVICE... — fail the release when a container of the
# stack carries a deployment plumbing key. Exited one-shots count: they read the
# same env surface as the service they belong to.
assert_no_plumbing_env() {
  local svc cid key keys leaked=""
  for svc in "$@"; do
    cid="$(newest_container "$svc")"
    [ -n "$cid" ] || continue
    keys="$(container_env_keys "$cid")"
    for key in $PLUMBING_ENV_KEYS; do
      printf '%s\n' "$keys" | grep -qx "$key" || continue
      leaked="$leaked $svc:$key"
    done
  done
  [ -z "$leaked" ] || ready_fail "deployment plumbing reached the container env (ADR-093 D4):$leaked"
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
        echo "  4. rerun: ${INSTALL_DIR:-<install dir>}/scripts/deploy.sh"
        echo "do not drop or rewrite data to get past a guard; it is protecting existing rows."
      } >&2
    fi
    if [ "$clickhouse_recovery" -eq 1 ]; then
      {
        echo "--- recovery ---"
        echo "  1. docker compose logs clickhouse-migrate   # confirm the failing statement"
        echo "  2. select * from _clickhouse_schema_migrations order by version;"
        echo "  3. fix the migration in the backend image as a new forward V<version> file"
        echo "  4. publish a release, then rerun: ${INSTALL_DIR:-<install dir>}/scripts/deploy.sh"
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

# --- Release plan, report and the shared event log (ADR-092 D2, ADR-094) ---
#
# A deploy must say what it is about to change, what it changed, and leave both
# records where the other repository's pipeline can read them. The event log is
# append-only and deploy.sh is its only writer; readers tail the last lines.
#
# The release plan is also the approval contract (ADR-094): its canonical JSON
# is content-addressed (`planId = sha256(canonical plan JSON)`), written to
# `release-notes/<planId>.json`, and `deploy.sh --apply <planId>` executes only
# that file. Every fact is read from the instance — the merged compose model,
# the containers, the databases, the image payloads and Secrets Manager — never
# from a repository checkout, and a failed read aborts instead of degrading to
# an empty plan.

DEPLOY_EVENTS_FILE="deploy-events.jsonl"
RELEASE_NOTES_DIR="release-notes"
PLAN_SCHEMA_VERSION=1
DEFAULT_PLAN_TTL_SECONDS=3600

# ps_snapshot — echo the stack's containers as a normalized JSON array
# [{service, name, id, image}]. `-a` is mandatory: one-shot migration and seed
# containers have already exited and plain `ps` would hide them.
ps_snapshot() {
  $COMPOSE ps -a --format json 2>/dev/null \
    | jq -cs 'flatten | map({service: (.Service // ""), name: (.Name // ""), id: (.ID // ""), image: (.Image // "")}) | sort_by(.service)' \
      2>/dev/null || echo '[]'
}

# desired_images — echo "service<TAB>image" for every service in the merged
# compose model, i.e. the references this run wants running.
desired_images() {
  $COMPOSE config --format json 2>/dev/null \
    | jq -r '.services | to_entries[] | "\(.key)\t\(.value.image // "")"' 2>/dev/null || true
}

# desired_service_hashes — echo "service<TAB>hash" for every service in the
# merged compose model. The hash has to be the value compose stores in the
# com.docker.compose.config-hash label of the container it created, because
# comparing the two is exactly the decision `up -d` makes. `config --hash` alone
# is not that value for env_file services (it hashes before env_file resolution),
# so the model is hashed through env_normalized_overlay. A failure is fatal — the
# old dry-run text parser turned one into an empty plan (ADR-094 D5).
desired_service_hashes() {
  local model overlay out rc
  model="$($COMPOSE config --format json 2>/dev/null)" || return 1
  overlay="$(mktemp "${TMPDIR:-/tmp}/deploy-env-overlay.XXXXXX")" || return 1
  if ! env_normalized_overlay "$model" >"$overlay"; then
    rm -f "$overlay"
    return 1
  fi
  out="$($COMPOSE -f "$overlay" config --hash '*' 2>/dev/null)"
  rc=$?
  rm -f "$overlay"
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | awk 'NF == 2 { print $1 "\t" $2 }'
}

# env_normalized_overlay MODEL_JSON — write a compose overlay that replaces every
# service's env_file with the environment the model already resolved. `config
# --hash` hashes the definition *before* env_file resolution while the container
# label carries the resolved value, so on compose 2.40 a service that reads
# `env_file: ./.env` never compares equal: the plan reported it as `recreate` on
# every run and stayed blind to env changes (R113-02/R113-04). Inlining the
# resolved env makes the model hash and the label the same fact, so both an env
# change and a compose edit show up as one recreate. `!reset` needs compose
# >= 2.24, the same floor the profile-gated frontend already requires.
env_normalized_overlay() {
  printf '%s' "$1" | jq -r '
    "services:",
    (.services | to_entries[]
     | "  \(.key|@json):",
       "    env_file: !reset []",
       (if ((.value.environment // {}) | length) > 0
        then "    environment:",
             (.value.environment | to_entries[]
              | "      \(.key|@json): \(.value|@json)")
        else empty end))'
}

# current_service_json SERVICE — echo the newest container of SERVICE as
# {service, image, state, hash}; `{}` when the service has no container yet.
current_service_json() {
  local service="$1" cid image state hash
  cid="$(newest_container "$service")"
  if [ -z "$cid" ]; then
    printf '{}'
    return 0
  fi
  image="$(docker inspect --format '{{.Config.Image}}' "$cid" 2>/dev/null || true)"
  state="$(docker inspect --format '{{.State.Status}}' "$cid" 2>/dev/null || true)"
  hash="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$cid" 2>/dev/null || true)"
  [ "$hash" = "<no value>" ] && hash=""
  jq -cn --arg service "$service" --arg image "$image" --arg state "$state" --arg hash "$hash" \
    '{service: $service, image: $image, state: $state, hash: $hash}'
}

# release_plan_images_json — echo [{service, from, to}] for every service whose
# running reference differs from the one the merged model asks for.
release_plan_images_json() {
  local service image current rows=""
  while IFS="$(printf '\t')" read -r service image; do
    [ -n "$service" ] && [ -n "$image" ] || continue
    current="$(current_service_json "$service")"
    rows="$rows$(printf '%s' "$current" \
      | jq -r --arg service "$service" --arg to "$image" \
        'select((.image // "") != $to) | [$service, (.image // ""), $to] | @tsv')"$'\n'
  done < <(desired_images)
  printf '%s' "$rows" \
    | jq -Rcs 'split("\n") | map(select(length > 0) | split("\t") | {service: .[0], from: (.[1] // ""), to: (.[2] // "")})'
}

# release_plan_services_json HASHES — echo [{service, action}] for every service
# `up -d` will create, recreate, start or run, by comparing the model's hash
# with the container's. One-shots have already exited by definition, so they are
# reported as `run` unless their definition changed (`recreate`).
release_plan_services_json() {
  local hashes="$1" service hash current current_hash state action rows=""
  while IFS="$(printf '\t')" read -r service hash; do
    [ -n "$service" ] || continue
    current="$(current_service_json "$service")"
    current_hash="$(printf '%s' "$current" | jq -r '.hash // ""')"
    state="$(printf '%s' "$current" | jq -r '.state // ""')"
    if is_one_shot "$service"; then
      if [ -n "$state" ] && [ -n "$current_hash" ] && [ "$current_hash" != "$hash" ]; then
        action="recreate"
      else
        action="run"
      fi
    elif [ -z "$state" ]; then
      action="create"
    elif [ -z "$current_hash" ] || [ "$current_hash" != "$hash" ]; then
      action="recreate"
    elif [ "$state" != "running" ]; then
      action="start"
    else
      continue
    fi
    rows="$rows$service"$'\t'"$action"$'\n'
  done <<<"$hashes"
  printf '%s' "$rows" \
    | jq -Rcs 'split("\n") | map(select(length > 0) | split("\t") | {service: .[0], action: .[1]})'
}

# image_run_sh IMAGE SCRIPT — run a POSIX shell snippet inside IMAGE without a
# network. Used to read migration payloads out of the image, which is what the
# instance actually deploys (ADR-094 D5).
image_run_sh() {
  docker run --rm --network none --entrypoint sh "$1" -c "$2"
}

# postgres_pending_migrations_json — echo the migration names in the backend
# image that are not applied in `_prisma_migrations`. Applied-but-modified
# migrations and applied migrations whose file disappeared abort the plan: the
# deployment would fail at the same point with a less specific message.
postgres_pending_migrations_json() {
  local applied shipped name checksum
  local -a pending=()
  local -A seen=()
  applied="$(printf '%s\n' \
    "SELECT migration_name, checksum FROM _prisma_migrations WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL ORDER BY migration_name;" \
    | $COMPOSE exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tA')" \
    || die "could not read _prisma_migrations from postgres; is the stack running?"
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
# clickhouse-migrate service, so the plan scans exactly the trees the one-shot
# will scan.
clickhouse_module_roots() {
  $COMPOSE config --format json 2>/dev/null \
    | jq -r '.services["clickhouse-migrate"].command // []
             | if type == "array" then .[] else split(" ")[]
             end
             | select(startswith("--modules-root=")) | sub("^--modules-root="; "")'
}

# clickhouse_pending_migrations_json — echo the V<version> files in the backend
# image that `_clickhouse_schema_migrations` has not recorded. Hosts without a
# clickhouse-migrate service report an empty list.
clickhouse_pending_migrations_json() {
  if ! $COMPOSE config --services 2>/dev/null | grep -qx clickhouse-migrate; then
    printf '[]'
    return 0
  fi
  local roots root applied version file shipped
  local -a pending=()
  local -A seen=()
  roots="$(clickhouse_module_roots)" || die "could not read the clickhouse-migrate command from the compose model"
  [ -n "$roots" ] || die "clickhouse-migrate declares no --modules-root; the plan cannot know which trees to scan"
  applied="$($COMPOSE exec -T clickhouse sh -c \
    'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --database "$CLICKHOUSE_DB" --query "SELECT version FROM _clickhouse_schema_migrations ORDER BY version"' \
    2>/dev/null)" \
    || die "could not read _clickhouse_schema_migrations from clickhouse; is the stack running?"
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

# --- The environment secret: one read, one render (ADR-093, ADR-094) ---
#
# The secret is the desired env surface; `.env` at the install root is only its
# rendered cache for compose. A plan must describe the model `--apply` will run,
# and `--apply` re-renders `.env` before it converges, so planning against the
# previous render would approve one model and execute another (ADR-094 D5,
# 补记 C). `--plan` / `--apply` therefore render `.env` from the secret before
# they compare anything, and both go through load_env_secret so the render and
# the plan's env fact come from the same read.

# load_env_secret — fetch the environment secret once per run into
# ENV_SECRET_JSON. It must be called in this shell, never inside `$(…)`: a
# failed read has to abort the run here, because a command substitution would
# hand the empty string to the renderer and truncate `.env` (R113-01).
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

# env_secret_json — echo the secret JSON, loading it on first use. Safe in an
# argument position once load_env_secret has run in this shell, because the
# cache then makes the subshell copy a no-op read.
env_secret_json() {
  load_env_secret
  printf '%s' "$ENV_SECRET_JSON"
}

# render_env_file SECRET_JSON DEST — write the secret as KEY=VALUE lines for
# compose's env_file. jq -R escapes newlines as \n; the shell never re-parses
# these lines, they are written raw and compose reads them line by line with
# "export KEY=VALUE" semantics. The mode is 600 because the file holds the
# secret's values; the caller's umask is restored before returning. The file is
# replaced atomically: an empty secret or a failed transform must leave the
# previous `.env` in place (R113-01).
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

# release_plan_env_json — echo [{key, services}] for every key in the Secrets
# Manager secret and the services whose resolved compose model reads it. The
# model is the truth (ADR-093 D4): a key only backend reads appears only there,
# and a key no service reads lists an empty service set.
release_plan_env_json() {
  local secret_string keys_json services_json model secret_id
  secret_string="$(env_secret_json)"
  secret_id="$(json_val "$ENV_CONFIG" secretId)"
  keys_json="$(printf '%s' "$secret_string" | jq -c 'keys | sort')" \
    || die "secret $secret_id is not a JSON object"
  model="$($COMPOSE config --format json 2>/dev/null)" || die "the merged compose model is unavailable"
  services_json="$(printf '%s' "$model" \
    | jq -c '[.services | to_entries[] | {service: .key, keys: ((.value.environment // {}) | keys)}]')" \
    || die "could not read the service env surface from the compose model"
  jq -cn --argjson keys "$keys_json" --argjson services "$services_json" '
    [$keys[] as $key
     | {key: $key,
        services: ([$services[] | select(.keys | index($key)) | .service] | sort)}]
    | sort_by(.key)'
}

# release_plan_json CREATED EXPIRES IMAGES SERVICES MIGRATIONS ENV — assemble
# the schemaVersion 1 plan and canonicalize it (sorted keys, no whitespace).
release_plan_json() {
  jq -cn --argjson schemaVersion "$PLAN_SCHEMA_VERSION" \
    --arg created "$1" --arg expires "$2" \
    --argjson images "$3" --argjson services "$4" \
    --argjson migrations "$5" --argjson env "$6" \
    '{schemaVersion: $schemaVersion, createdAt: $created, expiresAt: $expires,
      images: $images, services: $services, migrations: $migrations, env: $env}' \
    | jq -S -c .
}

# service_running SERVICE — true when the merged stack has SERVICE running.
service_running() {
  $COMPOSE ps --services --status running 2>/dev/null | grep -qx "$1"
}

# compute_release_plan [allow-degraded] — echo the canonical plan for the
# desired model and the instance it would converge. `--plan` / `--apply` call
# it strict: every fact must be readable. The no-argument convergence passes
# `allow-degraded`, because a stopped stack must still be recoverable by the
# same command; in that case the unreadable database facts are recorded as
# empty with a warning instead of blocking the recovery.
compute_release_plan() {
  local allow_degraded="${1:-false}"
  local ttl="${DEPLOY_PLAN_TTL_SECONDS:-$DEFAULT_PLAN_TTL_SECONDS}" created expires_epoch
  local hashes images services migrations env postgres clickhouse
  case "$ttl" in
    '' | *[!0-9]*) die "DEPLOY_PLAN_TTL_SECONDS must be a positive integer; got: $ttl" ;;
  esac
  [ "$ttl" -gt 0 ] || die "DEPLOY_PLAN_TTL_SECONDS must be a positive integer; got: $ttl"
  hashes="$(desired_service_hashes)" || die "the compose model is unavailable (config --hash)"
  [ -n "$hashes" ] || die "the compose model declares no services"
  images="$(release_plan_images_json)"
  services="$(release_plan_services_json "$hashes")"
  if [ "$allow_degraded" = true ]; then
    if service_running postgres; then
      postgres="$(postgres_pending_migrations_json)" || {
        echo "WARNING: postgres migration facts are unavailable; the deploy event records none" >&2
        postgres='[]'
      }
    else
      echo "WARNING: postgres is not running; the deploy event records no pending migrations" >&2
      postgres='[]'
    fi
    if $COMPOSE config --services 2>/dev/null | grep -qx clickhouse-migrate && ! service_running clickhouse; then
      echo "WARNING: clickhouse is not running; the deploy event records no pending migrations" >&2
      clickhouse='[]'
    else
      clickhouse="$(clickhouse_pending_migrations_json)" || {
        echo "WARNING: clickhouse migration facts are unavailable; the deploy event records none" >&2
        clickhouse='[]'
      }
    fi
  else
    postgres="$(postgres_pending_migrations_json)"
    clickhouse="$(clickhouse_pending_migrations_json)"
  fi
  migrations="$(jq -cn --argjson postgres "$postgres" --argjson clickhouse "$clickhouse" \
    '{postgres: $postgres, clickhouse: $clickhouse}')"
  env="$(release_plan_env_json)"
  created="$(utc_now)"
  expires_epoch=$(( $(epoch_of_iso8601 "$created") + ttl ))
  release_plan_json "$created" "$(iso8601_of_epoch "$expires_epoch")" "$images" "$services" "$migrations" "$env"
}

# --- Content addressing and plan validation (ADR-094 D1/D2) ---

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

# plan_id_of_text JSON — the planId is the hash of the canonical bytes without a
# trailing newline, so any reader recomputes it with
# `jq -S -c . <plan> | tr -d '\n' | sha256sum`. Canonicalizing here means the
# id does not depend on how the caller happened to order the keys.
plan_id_of_text() { printf '%s' "$1" | jq -S -c . | tr -d '\n' | sha256_text; }

plan_canonical_of_file() { jq -S -c . "$1"; }

plan_id_of_file() {
  local canonical
  canonical="$(plan_canonical_of_file "$1")" || return 1
  plan_id_of_text "$canonical"
}

plan_file_for_id() { printf '%s/%s/%s.json' "$INSTALL_DIR" "$RELEASE_NOTES_DIR" "$1"; }

plan_body_of_file() {
  jq -S -c '{images: .images, services: .services, migrations: .migrations, env: .env}' "$1"
}

plan_body_of_text() {
  printf '%s' "$1" | jq -S -c '{images: .images, services: .services, migrations: .migrations, env: .env}'
}

# plan_changed_fields APPROVED CURRENT — echo the fact groups whose content
# differs, space separated, for the drift refusal message. Field names stay
# unquoted: `changed: services`, not `changed: "services"` (ADR-094 发现 4).
plan_changed_fields() {
  jq -nr --argjson approved "$1" --argjson current "$2" '
    ["images", "services", "migrations", "env"] as $fields
    | [$fields[] as $field | select($approved[$field] != $current[$field]) | $field]
    | join(" ")'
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
  local file="${INSTALL_DIR}/${DEPLOY_EVENTS_FILE}"
  [ -f "$file" ] || return 1
  grep -qF "\"planId\":\"$1\"" "$file"
}

# write_release_plan PLAN — write release-notes/<planId>.json and echo the id.
write_release_plan() {
  local plan="$1" canonical id dir file
  canonical="$(printf '%s' "$plan" | jq -S -c .)" || die "could not canonicalize the release plan"
  id="$(plan_id_of_text "$canonical")"
  dir="${INSTALL_DIR}/${RELEASE_NOTES_DIR}"
  mkdir -p "$dir" || die "cannot create $dir"
  file="${dir}/${id}.json"
  # No trailing newline: the file's own bytes are the canonical form, so
  # `sha256sum < release-notes/<planId>.json` reproduces its name.
  printf '%s' "$canonical" >"$file" || die "cannot write $file"
  printf '%s' "$id"
}

# print_release_plan PLAN_ID PLAN — human-readable summary; the id stays the
# machine-readable output of `deploy.sh --plan`.
print_release_plan() {
  printf '%s' "$2" | jq -r --arg id "$1" '
    "=== release plan \($id) ===",
    "expires: \(.expiresAt)",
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

# write_plan_override PLAN_FILE OUT — render the approved image references as a
# compose override, so `--apply` converges to the plan's `to` values rather than
# to whatever the caller or the host config happens to say now. Returns 1 when
# the plan changes no image.
write_plan_override() {
  local plan_file="$1" out="$2" count
  count="$(jq -r '.images | length' "$plan_file")" || die "could not read $plan_file"
  [ "$count" -gt 0 ] || return 1
  jq -r '"services:\n" + ([.images[] | "  \(.service):\n    image: \"\(.to)\""] | join("\n"))' \
    "$plan_file" >"$out" || die "could not write $out"
}

# plan_image_writes PLAN_FILE — echo "configKey<TAB>reference" for every image
# change that has a key in deploy.config.json.
plan_image_writes() {
  jq -r '
    {backend: "backendImageTag", frontend: "frontendImageTag",
     "web-scanner": "webScannerImageTag", "penetration-runner": "penetrationRunnerImageTag"} as $keys
    | .images[] | select($keys[.service] != null and .to != "")
    | "\($keys[.service])\t\(.to)"' "$1"
}

# release_plan_approval ENV_CONFIG — echo the approval object, or nothing when
# this environment explicitly declares that it does not require approval.
# `approvalRequired` defaults to true: a host that has not declared anything is
# treated as protected, and staging opts out with an explicit false. No
# environment name is known here.
release_plan_approval() {
  local env_config="$1" required by ref
  required="$(jq -r 'if has("approvalRequired") then .approvalRequired else true end' "$env_config")" \
    || die "could not read approvalRequired from $env_config"
  case "$required" in
    true | false) ;;
    *) die "approvalRequired in $env_config must be true or false; got: $required" ;;
  esac
  by="${DEPLOY_APPROVED_BY:-}"
  ref="${DEPLOY_APPROVAL_REF:-}"
  if [ "$required" = true ] && { [ -z "$by" ] || [ -z "$ref" ]; }; then
    die "this environment requires approval: set DEPLOY_APPROVED_BY and DEPLOY_APPROVAL_REF for --apply"
  fi
  if [ -z "$by" ] && [ -z "$ref" ]; then
    return 0
  fi
  [ -n "$by" ] && [ -n "$ref" ] \
    || die "approval needs both DEPLOY_APPROVED_BY and DEPLOY_APPROVAL_REF"
  jq -cn --arg by "$by" --arg at "$(utc_now)" --arg ref "$ref" '{by: $by, at: $at, ref: $ref}'
}

# validate_release_plan PLAN_ID — die unless the approved plan exists, matches
# its id, has not expired and was never executed. Echoes the plan file path.
validate_release_plan() {
  local plan_id="$1" plan_file expired=0
  case "$plan_id" in
    '' | *[!0-9a-f]*) die "invalid plan id: $plan_id (expected 64 lowercase hex characters)" ;;
  esac
  [ "${#plan_id}" -eq 64 ] || die "invalid plan id: $plan_id (expected 64 lowercase hex characters)"
  plan_file="$(plan_file_for_id "$plan_id")"
  [ -f "$plan_file" ] || die "release plan not found: $plan_file"
  [ "$(plan_id_of_file "$plan_file")" = "$plan_id" ] \
    || die "release plan $plan_file does not match id $plan_id; the file was modified after approval"
  [ "$(jq -r '.schemaVersion // 0' "$plan_file")" = "$PLAN_SCHEMA_VERSION" ] \
    || die "release plan $plan_id has an unsupported schemaVersion"
  plan_is_expired "$plan_file" || expired=$?
  case "$expired" in
    0) die "release plan $plan_id expired at $(jq -r '.expiresAt' "$plan_file")" ;;
    1) ;;
    *) die "release plan $plan_id has no readable expiresAt" ;;
  esac
  if plan_is_executed "$plan_id"; then
    die "release plan $plan_id was already executed; generate a new plan with --plan"
  fi
  printf '%s' "$plan_file"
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
# this run actually replaced. The full plan and report stay in
# `deploy-events.jsonl` and the SSM output; a notification that forwarded the
# whole plan drowned those three facts in the per-key env listing (ADR-094
# amendment B).
deploy_summary_json() {
  jq -cn --argjson plan "$1" --arg planId "$2" --argjson report "$3" '
    {planId: $planId,
     images: ($plan.images | length),
     recreated: [$report[].service],
     migrations: {postgres: ($plan.migrations.postgres | length),
                  clickhouse: ($plan.migrations.clickhouse | length)},
     envKeys: ($plan.env | length)}'
}

# record_deploy_event PLAN REPORT WROTE PLAN_ID [APPROVAL_JSON] — append one
# line to the shared event log at the install root. `planId` makes a plan
# single-use (ADR-094), and `approval` is present only when the environment
# required or received one. Append-only, so a reader never races a rewrite; a
# failed append warns instead of failing an already-converged deploy.
record_deploy_event() {
  local plan="$1" report="$2" wrote="$3" plan_id="$4" approval="${5:-}"
  local file="${INSTALL_DIR}/${DEPLOY_EVENTS_FILE}" line
  if [ -n "$approval" ]; then
    line="$(jq -cn --arg ts "$(utc_now)" --arg planId "$plan_id" \
      --argjson plan "$plan" --argjson report "$report" --argjson wrote "$wrote" --argjson approval "$approval" \
      '{ts: $ts, planId: $planId, wrote: $wrote, plan: $plan, report: $report, approval: $approval}' \
      2>/dev/null)" || line=""
  else
    line="$(jq -cn --arg ts "$(utc_now)" --arg planId "$plan_id" \
      --argjson plan "$plan" --argjson report "$report" --argjson wrote "$wrote" \
      '{ts: $ts, planId: $planId, wrote: $wrote, plan: $plan, report: $report}' 2>/dev/null)" || line=""
  fi
  if [ -z "$line" ]; then
    echo "WARNING: could not format the deploy event; $file not updated" >&2
    return 0
  fi
  printf '%s\n' "$line" >>"$file" || echo "WARNING: could not append to $file" >&2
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

# export_deploy_env CONFIG — export every deployment key the compose model
# interpolates. Nothing is written to a file (ADR-093 amendment A): the process
# environment is the only channel, so a missing value fails the compose call
# instead of interpolating to empty.
export_deploy_env() {
  local file="$1"
  resolve_image_tags "$file"
  APP_NAME="$(json_val "$file" appName)"
  export APP_NAME
  ECR_REPOSITORY_PREFIX="$(json_val "$file" ecrRepositoryPrefix)"
  export ECR_REPOSITORY_PREFIX
  AWS_REGION="$(resolve_region "$file")"
  export AWS_REGION
}

# init_compose [OVERRIDE_FILE] — build the compose command shared by every
# script (ADR-093 D2). Three layers merge in a fixed order; datastore services
# live in the host's compose.datastores.yml, so no module-rendered layer exists
# any more. Interpolation reads .env (application keys) plus the deployment keys
# the entry script exported from deploy.config.json — deployment plumbing is
# never written to a file and never reaches a container. The optional override
# is the last layer and carries only the approved plan's image references
# (ADR-094); it wins over every layer beneath it.
init_compose() {
  COMPOSE="docker compose --project-directory ${INSTALL_DIR} -f ${INSTALL_DIR}/compose.framework.yml -f ${INSTALL_DIR}/compose.datastores.yml -f ${INSTALL_DIR}/compose.application.yml --env-file ${INSTALL_DIR}/.env"
  if [ -n "${1:-}" ]; then
    COMPOSE="$COMPOSE -f $1"
  fi
}
