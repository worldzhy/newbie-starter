#!/usr/bin/env bash
# Shared helpers for the deploy scripts. Sourced, never executed.
#
# Host config contract (ADR-006 C1): two host-owned JSON files live at the
# install root, created once by the operator and never overwritten by
# template sync. Framework scripts read them and fail fast on anything missing:
#
#   deploy.config.json  {"region", "backendImageTag", "webScannerImageTag", "penetrationRunnerImageTag", "frontendImageTag", "ecrRepositoryPrefix", "appName"}
#   env.config.json     {"region", "secretId", "siteDomain", "acmeEmail"}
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
ENV_CONFIG_SCHEMA='{"region": "<aws-region>", "secretId": "<stack>/<env>/env", "siteDomain": "<public domain>", "acmeEmail": "<letsencrypt contact>"}'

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
report_deploy_failure() {
  local code="${1:-1}" line="${2:-?}" svc cid state health exit_code shown=0
  trap - ERR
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
  exit "$code"
}

# install_failure_trap — route any non-zero exit through report_deploy_failure.
# Call once, after COMPOSE / INSTALL_DIR are set. Requires `set -E` so the trap
# also fires inside functions.
install_failure_trap() {
  DEPLOY_FAILURE_TRAP=1
  trap 'report_deploy_failure "$?" "$LINENO"' ERR
}

# --- Release plan, report and the shared event log (ADR-092 D2) ---
#
# A deploy must say what it is about to change, what it changed, and leave both
# records where the other repository's pipeline can read them. The event log is
# append-only and deploy.sh is its only writer; readers tail the last lines.

DEPLOY_EVENTS_FILE="deploy-events.jsonl"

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

# deploy_plan_json BEFORE_SNAPSHOT — echo the structured plan for `up -d`:
# [{service, action, from, to}] for every container compose itself says it will
# create, recreate or start (`--dry-run up -d`, ADR-092 D2). The affected set is
# compose's own diff, not a list this script keeps.
deploy_plan_json() {
  local before="$1" dry desired
  dry="$($COMPOSE --dry-run up -d 2>&1)" || { printf '[]'; return 0; }
  desired="$(desired_images)"
  printf '%s\n' "$dry" \
    | sed -nE 's/^[[:space:]]*Container[[:space:]]+([^[:space:]]+)[[:space:]]+([A-Za-z]+).*$/\1\t\2/p' \
    | while IFS="$(printf '\t')" read -r name action; do
        service="${name#"${APP_NAME}-"}"
        service="${service%-*}"
        printf '%s\t%s\t%s\t%s\n' "$service" "$action" \
          "$(printf '%s\n' "$before" | jq -r --arg s "$service" '.[] | select(.service == $s) | .image' | head -1)" \
          "$(printf '%s\n' "$desired" | awk -F'\t' -v s="$service" '$1 == s {print $2; exit}')"
      done \
    | jq -Rcs 'split("\n") | map(select(length > 0) | split("\t") | {service: .[0], action: .[1], from: (.[2] // ""), to: (.[3] // "")}) | map(select(.action != "Noop"))'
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

# record_deploy_event PLAN REPORT WROTE — append one line to the shared event
# log at the install root. Append-only, so a reader never races a rewrite; a
# failed append warns instead of failing an already-converged deploy.
record_deploy_event() {
  local plan="$1" report="$2" wrote="$3" file="${INSTALL_DIR}/${DEPLOY_EVENTS_FILE}" line
  line="$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson plan "$plan" --argjson report "$report" --argjson wrote "$wrote" \
    '{ts: $ts, wrote: $wrote, plan: $plan, report: $report}' 2>/dev/null)" || line=""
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

# init_compose — build the compose command shared by every script (ADR-093 D2).
# Three layers merge in a fixed order; datastore services live in the host's
# compose.datastores.yml, so no module-rendered layer exists any more.
# Interpolation reads .env (application keys) plus the deployment keys the entry
# script exported from deploy.config.json — deployment plumbing is never written
# to a file and never reaches a container.
init_compose() {
  COMPOSE="docker compose --project-directory ${INSTALL_DIR} -f ${INSTALL_DIR}/compose.framework.yml -f ${INSTALL_DIR}/compose.datastores.yml -f ${INSTALL_DIR}/compose.application.yml --env-file ${INSTALL_DIR}/.env"
}
