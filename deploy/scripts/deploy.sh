#!/usr/bin/env bash
# Export this instance's actual state, and apply one approved release.
#
# Usage:
#   deploy.sh --observe            write the actual state as JSON to stdout, change nothing
#   deploy.sh --apply <releaseId>  fetch that release and converge the stack to it
#
# The instance has two verbs and no planner (devbie ADR-098 D3). CI renders,
# packs and identifies a release; this script only reports what runs and applies
# the bundle it is pointed at. Fetching the bundle from
# `s3://<RELEASE_BUCKET>/releases/<releaseId>/` and verifying its digest are
# `--apply`'s first steps, so no byte of the release reaches the install root
# before the approval it carries has been checked (ADR-098 D5/D10.2). There is
# deliberately no no-argument convergence and no `--plan`: a release always
# names its `releaseId`, so what was approved and what ran cannot be two
# different documents.
#
# `--apply` refuses three things, all about identity (ADR-098 D4):
#
#   1. the bundle does not hash to the requested `releaseId`;
#   2. the bundle was assembled for another environment;
#   3. the release requires an approval the caller did not bring — required by
#      either this host's `env.config.json` or the bundle's `release.json`, so a
#      bundle can tighten the policy but never relax it.
#
# A refusal writes no event, touches no artifact and changes no container: a
# refusal is not a release.
#
# The exit code is a readiness judgement, not just compose's (ADR-047): every
# service in the stack must be healthy/running (one-shots must exit 0), and a
# failure prints its own diagnostics instead of a bare exit status.
set -eEuo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  cat >&2 <<'USAGE'
usage: deploy.sh --observe | --apply <releaseId>

  --observe            export the actual state as JSON and change nothing
  --apply <releaseId>  fetch that released bundle, verify it and converge to it
USAGE
  exit 2
}

MODE=""
RELEASE_ID=""
case "${1:-}" in
  --observe)
    [ "$#" -eq 1 ] || usage
    MODE=observe
    ;;
  --apply)
    [ "$#" -eq 2 ] || usage
    MODE=apply
    RELEASE_ID="$2"
    ;;
  *)
    usage
    ;;
esac

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_CONFIG="$INSTALL_DIR/env.config.json"
require_config "$ENV_CONFIG" "$ENV_CONFIG_SCHEMA" region secretId appName environment approvalRequired
ENVIRONMENT="$(json_val "$ENV_CONFIG" environment)"
case "$ENVIRONMENT" in
  staging | production) ;;
  *)
    die "env.config.json:environment must be staging or production; got: $ENVIRONMENT (dev never deploys, ADR-096 D2)"
    ;;
esac
# The host's approval policy is one of the two inputs `--apply` reads; the
# bundled `release.json` is the other, and the stricter of the two wins
# (ADR-098 D4).
HOST_APPROVAL_REQUIRED="$(json_val "$ENV_CONFIG" approvalRequired)"
case "$HOST_APPROVAL_REQUIRED" in
  true | false) ;;
  *) die "env.config.json:approvalRequired must be true or false; got: $HOST_APPROVAL_REQUIRED" ;;
esac
APP_NAME="$(json_val "$ENV_CONFIG" appName)"
export APP_NAME
AWS_REGION="$(resolve_region "$ENV_CONFIG")"
export AWS_REGION

install_failure_trap

# Serialize against this install directory: two releases may overlap on one
# host, and both would fetch artifacts and write the actual-state record in
# place. The kernel releases the lock when the script exits, so a crashed run
# leaves no stale lock; `--observe` takes it too, because it reads the same
# state an apply writes.
if command -v flock >/dev/null 2>&1; then
  exec 9>"${INSTALL_DIR}/.deploy-lock"
  flock -w 900 9 || die "another deploy has held ${INSTALL_DIR}/.deploy-lock for 900s; refusing to run concurrently"
else
  echo "WARNING: flock not available; concurrent deploys are not serialized" >&2
fi

# --- --observe: export the actual state, change nothing ----------------------
if [ "$MODE" = "observe" ]; then
  # The applied bundle is the model every verb reads, so a missing one means no
  # release ever converged here — not something to assemble on the host.
  [ -f "${INSTALL_DIR}/compose.yml" ] \
    || die "no compose.yml at $INSTALL_DIR; no release has been applied on this host yet"

  # Interpolation values come from the secret, and the rendered env file is a
  # cache rather than a fact. This run writes that cache to a temporary file and
  # deletes it on exit, so observing a host never touches the install root.
  OBSERVE_ENV_FILE="$(mktemp "${TMPDIR:-/tmp}/observe-env.XXXXXX")"
  trap 'rm -f "$OBSERVE_ENV_FILE"' EXIT
  init_compose "$OBSERVE_ENV_FILE"
  load_env_secret
  render_env_file "$ENV_SECRET_JSON" "$OBSERVE_ENV_FILE"
  # No image is pulled and no manifest is read: the applied migration sets come
  # from the databases, the release this host runs comes from `deployed.json`
  # (ADR-098 D8), and the value changes come from comparing this rendering with
  # the applied `.env`. Progress goes to stderr because stdout is the JSON CI
  # parses.
  observed_state_json "$OBSERVE_ENV_FILE"
  exit 0
fi

# --- --apply: fetch, verify, converge ----------------------------------------
BUNDLE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/release.XXXXXX")" \
  || die "cannot create a temporary directory for the release bundle"
trap 'rm -rf "$BUNDLE_DIR"' EXIT

# The secret is the first read: it carries the bucket the bundle lives in, and a
# failed read must abort here rather than hand an empty value downstream
# (R113-01).
load_env_secret
fetch_release_bundle "$RELEASE_ID" "$BUNDLE_DIR"
# A bundle assembled by a newer CI than this host: hand the scripts over from the
# channel the release role writes, then re-exec, because a host can only verify a
# format it knows (ADR-101 D3). Nothing about containers has happened yet, and a
# second pass that still cannot read the list refuses instead of looping.
if ! bundle_generation_supported "$BUNDLE_DIR"; then
  [ "${SCRIPTS_INSTALLED_FROM_CHANNEL:-0}" = 1 ] \
    && die "release $RELEASE_ID still carries a file list this host cannot read after the handover (reason: host-generation)"
  install_scripts_from_channel "$RELEASE_ID"
fi
validate_release_bundle "$RELEASE_ID" "$BUNDLE_DIR"
APPROVAL_JSON="$(release_bundle_approval "$BUNDLE_DIR")"

# Every refusal happens before the install root changes: the env key check only
# needs the bundle and the secret, so a secret that cannot serve this release
# fails with nothing written.
verify_env_keys_complete "$BUNDLE_DIR"

# From here on the install root describes the new release. The bundle is the
# approved content, so landing it is the first write `--apply` performs
# (ADR-098 D3/D5).
land_release_bundle "$BUNDLE_DIR"

# `.env` is the rendered cache of the secret: compose interpolates the model's
# `${KEY}` placeholders from it, and backup.sh reads the values it does not hold
# itself.
init_compose
render_env_file "$ENV_SECRET_JSON" "${INSTALL_DIR}/.env"

print_release_manifest "$BUNDLE_DIR" "$RELEASE_ID"

# Migration payloads are read out of the image this release runs, so the check
# below compares the database with the bytes that would execute (ADR-098 D8).
BACKEND_IMAGE="$(backend_image)"
export BACKEND_IMAGE
[ -n "$BACKEND_IMAGE" ] || die "compose.yml declares no backend image; the migration checks cannot run"
registry_login
# The only image action of any verb: before this line the host may hold no layer
# of this release, and a failed pull leaves every container untouched (D5).
if ! $COMPOSE pull; then
  # A reader cannot tell "the image is private" from "the reference is wrong";
  # say which one is likely when the secret carries no registry credential at
  # all (ADR-107 D2).
  if [ -z "$(secret_value REGISTRY_USERNAME)" ] && [ -z "$(secret_value REGISTRY_TOKEN)" ] \
    && [ -z "$(secret_value DOCKER_AUTH_CONFIG)" ]; then
    echo "NOTE: if these images are private, the environment secret is missing REGISTRY_USERNAME / REGISTRY_TOKEN (ADR-107)" >&2
  fi
  die "compose pull failed for release $RELEASE_ID; no container was changed"
fi
# Containers no row declares — the images a row's code creates at run time — are
# outside `compose pull`, so the bundle names them in `runtime-images.json` and
# this pulls them too (ADR-099 D4).
prepull_runtime_images "$INSTALL_DIR"
# The host's own scripts ship inside that image too, and a release that fixes
# one must land it here: nothing else writes them after the first bootstrap.
install_scripts_from_bundle "$BACKEND_IMAGE"
verify_migrations_against_image

# How this run relates to what is deployed now: a new release, a replay of the
# deployed one (the secret-rotation path) or a rollback to a superseded one
# (ADR-098 D4, R114-08). Recorded, never refused.
KIND="$(release_apply_kind "$RELEASE_ID")"
if [ "$KIND" = "rollback" ]; then
  echo "NOTE: release $RELEASE_ID was applied before and is not the deployed release ($(deployed_release_id)); this apply rolls back to it" >&2
fi

BEFORE="$(ps_snapshot)"
# `--remove-orphans` is how a row the release dropped leaves the host.
$COMPOSE up -d --remove-orphans
# Enumerate with -a: a one-shot that has already exited is exactly what the
# readiness gate must inspect.
mapfile -t DEPLOYED_SERVICES < <($COMPOSE ps -a --services)
[ "${#DEPLOYED_SERVICES[@]}" -gt 0 ] || ready_fail "no services found after up -d; nothing to verify"
wait_for_services_ready "${DEPLOYED_SERVICES[@]}"

AFTER="$(ps_snapshot)"
REPORT="$(deploy_report_json "$BEFORE" "$AFTER")"
echo "=== deploy report ==="
print_change_lines "$REPORT"

# The record of what runs now, written only here (ADR-098 D6). It is rewritten
# before the event so a reader that walks both files sees the newer state with
# the event that produced it.
write_deployed_state "$RELEASE_ID"

# The Caddyfile is bind-mounted, so compose does not recreate caddy when only
# that file changed; a new domain or proxy rule would otherwise keep serving the
# old config until someone restarted the container by hand (R53-12). Validation
# runs first: a bad config keeps the previous one serving.
if service_running caddy; then
  if $COMPOSE exec -T caddy caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null; then
    $COMPOSE exec -T caddy caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
    echo "caddy reloaded with the applied Caddyfile"
  else
    ready_fail "the applied Caddyfile failed validation; refusing to reload caddy (the previous config keeps serving)"
  fi
fi

# One machine-readable line for the pipeline's chat notification: the release,
# how it relates to the previous one, and the containers it replaced. The full
# manifest and report stay in the SSM output and the event log.
echo "=== deploy summary ==="
deploy_summary_json "$RELEASE_ID" "$KIND" "$REPORT" "$(secret_digest)"
record_deploy_event "$RELEASE_ID" "$KIND" "$REPORT" "$APPROVAL_JSON"
echo "=== deploy end ==="

docker image prune -f >/dev/null
echo "deploy.sh completed"