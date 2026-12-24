#!/usr/bin/env bash
# Host entry point: turn a provisioned instance into one this project's release
# can apply to (devbie ADR-106).
#
# Zero arguments. The identity comes from one source only — the instance tags
# `App` and `Environment` — so the file this script writes cannot disagree with
# the machine the release selected (D1):
#
#   appName          tag `App`
#   environment      tag `Environment`
#   secretId         <appName>/<environment>/env
#   region           IMDS placement/region
#   approvalRequired true (a bundle may tighten the policy, never relax it)
#
# Four steps, nothing else (D2):
#
#   1. read the identity and cross-check it (D1, D4);
#   2. read `/<app>/<env>/host-scripts`, fetch that tarball out of the release
#      bucket and verify its sha256 (ADR-101 D3);
#   3. install it at `$INSTALL_ROOT/scripts`, write `env.config.json` only when
#      it is absent;
#   4. `exec $INSTALL_ROOT/scripts/deploy.sh --apply <releaseId>`.
#
# It creates no infrastructure: no instance, no IAM, no DNS record, no
# certificate, no docker. Instances, roles, records and certificates belong to
# the host (ADR-009); docker is `deploy/scripts/provision.sh`, which may run
# before or after this script.
#
# It never chooses a release: `releaseId` and the script bytes both come from the
# record the release role writes after the approval (ADR-101 D3). The apply job
# delivers this file as the SSM payload — the same job that writes that record —
# because `host-scripts` only exists between its publication and the apply, and
# no host-side trigger (user data, an operator) runs inside that window (D3).
#
# A host that wants other values pre-writes `$INSTALL_ROOT/env.config.json`: the
# file is never overwritten, and step 1 still refuses a file whose `environment`
# disagrees with the tag.
#
# Re-running is safe: the same record installs the same scripts over themselves,
# and `--apply` replays a release that already converged.
set -Eeuo pipefail

log() { echo "[install-host $(date -Is)] $*" >&2; }
die() {
  echo "[install-host $(date -Is)] ERROR: $*" >&2
  exit 1
}

# imds PATH — read one instance metadata path through a session token. The
# token is the reason this is not a bare curl: IMDSv2 is the default on every
# current AMI, and an unauthenticated read would fail with a bare 401.
imds() {
  local path="$1" token
  token="$(curl -sf --max-time 60 -X PUT http://169.254.169.254/latest/api/token \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')" || return 1
  curl -sf --max-time 60 -H "X-aws-ec2-metadata-token: $token" \
    "http://169.254.169.254${path}"
}

# --- 1. Identity --------------------------------------------------------------

# Everything below is a hard prerequisite named as such: a missing tool would
# otherwise surface as a confusing failure inside the fetch.
command -v jq >/dev/null 2>&1 || die "jq is not installed; run deploy/scripts/provision.sh on this host first"
command -v curl >/dev/null 2>&1 || die "curl is not installed; run deploy/scripts/provision.sh on this host first"
command -v aws >/dev/null 2>&1 || die "the AWS CLI is not installed; run deploy/scripts/provision.sh on this host first"
command -v docker >/dev/null 2>&1 || die "docker is not installed; run deploy/scripts/provision.sh on this host first (this script installs no software)"

REGION="$(imds /latest/meta-data/placement/region || true)"
[ -n "$REGION" ] || die "could not resolve the region from IMDS; this script reads it from the instance, not from an argument (ADR-106 D1)"
INSTANCE_ID="$(imds /latest/meta-data/instance-id || true)"
[ -n "$INSTANCE_ID" ] || die "could not read the instance id from IMDS; the identity comes from this instance's tags (ADR-106 D1)"

# The tag read is the one permission this script adds to the instance role
# (ADR-106 D4). Reading tags is reading identity, not creating resources.
TAGS="$(aws --region "$REGION" ec2 describe-tags \
  --filters "Name=resource-id,Values=${INSTANCE_ID}" \
  --query 'Tags[?Key==`App` || Key==`Environment`].[Key,Value]' \
  --output json 2>&1)" \
  || die "could not read the tags of ${INSTANCE_ID}; the instance role needs ec2:DescribeTags (ADR-106 D4). AWS said: ${TAGS}"

APP_NAME="$(jq -r 'map(select(.[0] == "App")) | .[0][1] // ""' <<<"$TAGS")"
ENVIRONMENT="$(jq -r 'map(select(.[0] == "Environment")) | .[0][1] // ""' <<<"$TAGS")"
[ -n "$APP_NAME" ] \
  || die "this instance carries no App tag; the apply job selects hosts on tag:App alongside tag:Environment (ADR-105 D9), and this script reads the same two (ADR-106 D1)"
[ -n "$ENVIRONMENT" ] \
  || die "this instance carries no Environment tag; the apply job selects hosts on tag:Environment alongside tag:App (ADR-105 D9), and this script reads the same two (ADR-106 D1)"
case "$ENVIRONMENT" in
  staging | production) ;;
  *) die "the Environment tag must be staging or production; got: $ENVIRONMENT (dev never deploys, ADR-096 D2)" ;;
esac

INSTALL_ROOT="/opt/${APP_NAME}"
SECRET_ID="${APP_NAME}/${ENVIRONMENT}/env"
ENV_CONFIG="${INSTALL_ROOT}/env.config.json"

# One fact, two consumers (D4): the apply job selects this host by tag and the
# host reads its identity from the file, so a file that disagrees would read the
# secret of another environment while serving this one. Only a pre-written file
# can diverge — this script writes one that cannot.
if [ -f "$ENV_CONFIG" ]; then
  EXISTING_ENV="$(jq -r '.environment // ""' "$ENV_CONFIG" 2>/dev/null || true)"
  [ "$EXISTING_ENV" = "$ENVIRONMENT" ] \
    || die "$ENV_CONFIG says environment '${EXISTING_ENV:-nothing}' but this instance is tagged Environment=${ENVIRONMENT}; refusing to run a host with two identities (ADR-106 D4)"
  log "keeping the existing $ENV_CONFIG"
fi

# --- 2. The script record the release role wrote ------------------------------

PARAM="/${APP_NAME}/${ENVIRONMENT}/host-scripts"
RECORD="$(aws --region "$REGION" ssm get-parameter --name "$PARAM" \
  --query 'Parameter.Value' --output text 2>&1)" \
  || die "could not read $PARAM; the instance role needs ssm:GetParameter on it (ADR-106 D4). AWS said: ${RECORD}"
[ -n "$RECORD" ] && [ "$RECORD" != "None" ] \
  || die "$PARAM is empty; the apply job writes it when it publishes the approved bundle, so apply once with an approved release (ADR-101 D3)"

RELEASE_ID="$(jq -r '.releaseId // ""' <<<"$RECORD" 2>/dev/null)" \
  || die "$PARAM is not readable JSON: ${RECORD}"
case "$RELEASE_ID" in
  '' | *[!0-9a-f]*) die "$PARAM names no release id: '${RELEASE_ID}' (expected 64 lowercase hex characters)" ;;
esac
[ "${#RELEASE_ID}" -eq 64 ] || die "$PARAM names a release id of ${#RELEASE_ID} characters; expected 64"
S3_KEY="$(jq -r '.s3Key // ""' <<<"$RECORD")"
RECORD_SHA="$(jq -r '.sha256 // ""' <<<"$RECORD")"
[ -n "$S3_KEY" ] && [ -n "$RECORD_SHA" ] \
  || die "$PARAM carries no s3Key/sha256; refusing to install scripts nobody identified (ADR-101 D3)"
[ "${#RECORD_SHA}" -eq 64 ] || die "$PARAM carries a sha256 of ${#RECORD_SHA} characters; expected 64"

# --- 3. Install the scripts, write the identity -------------------------------

SECRET_JSON="$(aws --region "$REGION" secretsmanager get-secret-value \
  --secret-id "$SECRET_ID" --query SecretString --output text 2>&1)" \
  || die "could not read secret $SECRET_ID; the instance role needs secretsmanager:GetSecretValue on it (AWS said: ${SECRET_JSON})"
BUCKET="$(jq -r '.RELEASE_BUCKET // ""' <<<"$SECRET_JSON" 2>/dev/null || true)"
[ -n "$BUCKET" ] \
  || die "the environment secret $SECRET_ID carries no RELEASE_BUCKET; the release bucket is part of this environment's identity (ADR-098 D1)"

# ADR-107 D5: a private registry needs both keys, and half a pair would fail
# much later, inside `docker login`, with a message that never names the secret.
REGISTRY_USERNAME="$(jq -r '.REGISTRY_USERNAME // ""' <<<"$SECRET_JSON" 2>/dev/null || true)"
REGISTRY_TOKEN="$(jq -r '.REGISTRY_TOKEN // ""' <<<"$SECRET_JSON" 2>/dev/null || true)"
if [ -n "$REGISTRY_USERNAME" ] && [ -z "$REGISTRY_TOKEN" ]; then
  die "the environment secret $SECRET_ID sets REGISTRY_USERNAME but not REGISTRY_TOKEN; a private registry needs both (ADR-107 D3)"
fi
if [ -z "$REGISTRY_USERNAME" ] && [ -n "$REGISTRY_TOKEN" ]; then
  die "the environment secret $SECRET_ID sets REGISTRY_TOKEN but not REGISTRY_USERNAME; a private registry needs both (ADR-107 D3)"
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/host-scripts.XXXXXX")" \
  || die "cannot create a temporary directory for the host scripts"
TARBALL="${STAGE}.tar.gz"
trap 'rm -rf "$STAGE" "$TARBALL"' EXIT

aws --region "$REGION" s3 cp --only-show-errors "s3://${BUCKET}/${S3_KEY}" "$TARBALL" \
  || die "could not fetch s3://${BUCKET}/${S3_KEY}; the instance role needs s3:GetObject on that key. The record in $PARAM names it (ADR-101 D3)"

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL_SHA="$(sha256sum "$TARBALL" | cut -d' ' -f1)"
else
  ACTUAL_SHA="$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)"
fi
[ "$ACTUAL_SHA" = "$RECORD_SHA" ] \
  || die "${S3_KEY} hashes to ${ACTUAL_SHA}, but $PARAM claims ${RECORD_SHA}; refusing to run scripts nobody authorized (ADR-101 D3)"

tar -xzf "$TARBALL" -C "$STAGE" || die "${S3_KEY} is not a readable tar.gz"
mkdir -p "${INSTALL_ROOT}/scripts"
for MEMBER in "$STAGE"/*.sh; do
  [ -e "$MEMBER" ] || continue
  install -m 0755 "$MEMBER" "${INSTALL_ROOT}/scripts/$(basename "$MEMBER")" \
    || die "could not install $(basename "$MEMBER") into ${INSTALL_ROOT}/scripts"
done
log "installed ${S3_KEY} at ${INSTALL_ROOT}/scripts for release ${RELEASE_ID}"

if [ ! -f "$ENV_CONFIG" ]; then
  jq -n \
    --arg region "$REGION" \
    --arg secretId "$SECRET_ID" \
    --arg appName "$APP_NAME" \
    --arg environment "$ENVIRONMENT" \
    '{region: $region, secretId: $secretId, appName: $appName, environment: $environment, approvalRequired: true}' \
    >"$ENV_CONFIG" \
    || die "could not write $ENV_CONFIG"
  chmod 0644 "$ENV_CONFIG"
  log "wrote $ENV_CONFIG from tags App=${APP_NAME} Environment=${ENVIRONMENT}"
fi

# --- 4. Hand over to the release ----------------------------------------------

log "handing over to ${INSTALL_ROOT}/scripts/deploy.sh --apply ${RELEASE_ID}"
exec "${INSTALL_ROOT}/scripts/deploy.sh" --apply "$RELEASE_ID"