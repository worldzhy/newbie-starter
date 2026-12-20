#!/usr/bin/env bash
# Behaviour tests for the instance side of the release contract (ADR-094,
# ADR-096 D4/D6/D11).
#
# The contract under test: a plan is canonical JSON addressed by the sha256 of
# its body without `planId`, so the instance can recompute the id from the file
# it was handed; and `--apply` refuses an expired plan, a replayed plan, a plan
# computed for another environment, a plan whose artifacts or stack facts no
# longer match, and a plan that requires an approval the caller did not bring.
# Rendering and planning are CI's job, so nothing here renders or plans.
#
# Pure bash + jq: no docker, no AWS, no network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$SCRIPT_DIR/../scripts/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

INSTALL_DIR="$TMP"
ENVIRONMENT=staging
export INSTALL_DIR ENVIRONMENT

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

source "$LIB"

# The "still valid" fixture must stay in the future for as long as this test
# exists: a literal near-term date turns the suite red months later for a reason
# unrelated to the code under test.
PLAN_BODY='{"schemaVersion":1,"environment":"staging","createdAt":"2026-12-21T00:00:00Z","expiresAt":"2099-01-01T00:00:00Z","approvalRequired":false,"artifacts":{"digest":"digest-1","files":[]},"images":[{"service":"backend","from":"repo/app@sha256:aaa","to":"repo/app@sha256:bbb"}],"services":[{"service":"backend","action":"recreate"},{"service":"db-seed","action":"run"}],"migrations":{"postgres":[],"clickhouse":[]},"env":[{"key":"APP_KEY","services":["backend"]}]}'

# make_plan BODY — write plans/<planId>.json the way the release ships it and
# echo the id. The id is the hash of the body without the id field, exactly what
# `planRelease` computes in CI.
make_plan() {
  local body="$1" id
  id="$(printf '%s' "$body" | jq -S -c . | tr -d '\n' | sha256_text)"
  mkdir -p "$TMP/plans"
  printf '%s' "$body" | jq -S -c --arg id "$id" '. + {planId: $id}' >"$TMP/plans/${id}.json"
  printf '%s' "$id"
}

PLAN_ID="$(make_plan "$PLAN_BODY")"
PLAN_FILE="$TMP/plans/${PLAN_ID}.json"

# 1. The instance recomputes the id from the file it was handed.
[ "$(plan_id_of_file "$PLAN_FILE")" = "$PLAN_ID" ] && ok "a plan hashes to its own id" \
  || bad "a plan hashes to its own id: $(plan_id_of_file "$PLAN_FILE") != $PLAN_ID"

# 2. A valid plan passes validation and reports its path.
[ "$(validate_release_plan "$PLAN_ID")" = "$PLAN_FILE" ] && ok "a valid plan passes validation" \
  || bad "a valid plan passes validation"

# 3. A tampered body no longer matches its id.
TAMPERED="$TMP/tampered"
mkdir -p "$TAMPERED/plans"
jq '.env = []' "$PLAN_FILE" >"$TAMPERED/plans/${PLAN_ID}.json"
if (INSTALL_DIR="$TAMPERED" validate_release_plan "$PLAN_ID") >/dev/null 2>&1; then
  bad "a plan modified after approval is refused"
else
  ok "a plan modified after approval is refused"
fi

# 4. Expiry is a hard refusal.
EXPIRED_BODY="$(printf '%s' "$PLAN_BODY" | jq -c '.expiresAt = "2020-01-02T00:00:00Z"')"
EXPIRED_ID="$(make_plan "$EXPIRED_BODY")"
if (validate_release_plan "$EXPIRED_ID") >/dev/null 2>&1; then
  bad "an expired plan is refused"
else
  ok "an expired plan is refused"
fi

# 5. A plan is single use: the event log records it once it has been applied.
printf '{"ts":"2026-12-21T00:00:00Z","planId":"%s"}\n' "$PLAN_ID" >"$TMP/events.jsonl"
if (validate_release_plan "$PLAN_ID") >/dev/null 2>&1; then
  bad "a replayed plan is refused"
else
  ok "a replayed plan is refused"
fi
rm -f "$TMP/events.jsonl"

# 6. A plan computed for another environment is refused: the same document must
#    not be executable against a different secret and domain.
PRODUCTION_BODY="$(printf '%s' "$PLAN_BODY" | jq -c '.environment = "production"')"
PRODUCTION_ID="$(make_plan "$PRODUCTION_BODY")"
if (validate_release_plan "$PRODUCTION_ID") >/dev/null 2>&1; then
  bad "a plan for another environment is refused"
else
  ok "a plan for another environment is refused"
fi

# 7. Approval is decided by the plan, not by the instance: a plan that requires
#    one is refused without credentials, and records who approved what.
APPROVAL_BODY="$(printf '%s' "$PLAN_BODY" | jq -c '.approvalRequired = true')"
APPROVAL_ID="$(make_plan "$APPROVAL_BODY")"
APPROVAL_FILE="$TMP/plans/${APPROVAL_ID}.json"
if (DEPLOY_APPROVED_BY= DEPLOY_APPROVAL_REF= release_plan_approval "$APPROVAL_FILE") >/dev/null 2>&1; then
  bad "a plan that requires approval rejects a missing approval"
else
  ok "a plan that requires approval rejects a missing approval"
fi
approval="$(DEPLOY_APPROVED_BY="alice" DEPLOY_APPROVAL_REF="run-42" release_plan_approval "$APPROVAL_FILE")"
[ "$(printf '%s' "$approval" | jq -r '[.by, .ref, (.at | length > 0)] | @csv')" = '"alice","run-42",true' ] \
  && ok "approval records by, ref and at" || bad "approval records by, ref and at: $approval"
[ -z "$(release_plan_approval "$TMP/plans/${PLAN_ID}.json")" ] \
  && ok "a plan that needs no approval yields no approval block" \
  || bad "a plan that needs no approval yields no approval block"

# 8. The approved artifacts are the executed artifacts: a changed or missing
#    rendered file is a refusal, not a deploy.
printf 'name: demo\n' >"$TMP/compose.yml"
COMPOSE_SHA="$(sha256_file "$TMP/compose.yml")"
ARTIFACT_BODY="$(printf '%s' "$PLAN_BODY" \
  | jq -c --arg sha "$COMPOSE_SHA" '.artifacts.files = [{path: "compose.yml", sha256: $sha}]')"
ARTIFACT_ID="$(make_plan "$ARTIFACT_BODY")"
ARTIFACT_FILE="$TMP/plans/${ARTIFACT_ID}.json"
[ -z "$(artifact_drift "$ARTIFACT_FILE")" ] && ok "the approved artifacts match the staged files" \
  || bad "the approved artifacts match the staged files: $(artifact_drift "$ARTIFACT_FILE")"
printf 'name: other\n' >"$TMP/compose.yml"
[ "$(artifact_drift "$ARTIFACT_FILE")" = " compose.yml" ] && ok "a changed artifact is drift" \
  || bad "a changed artifact is drift: [$(artifact_drift "$ARTIFACT_FILE")]"
rm -f "$TMP/compose.yml"
[ "$(artifact_drift "$ARTIFACT_FILE")" = " compose.yml(missing)" ] && ok "a missing artifact is drift" \
  || bad "a missing artifact is drift: [$(artifact_drift "$ARTIFACT_FILE")]"
printf 'name: demo\n' >"$TMP/compose.yml"

# 9. State drift: every fact the plan claims about the past is compared with
#    what the instance measures now (ADR-096 D6 refusal 3).
STEADY_FACTS='{"expected":{"backend":"h-new","postgres":"h-pg"},"hashes":{"backend":"h-new","postgres":"h-pg"},"images":{"backend":"repo/app@sha256:bbb","postgres":"pg@sha256:1"}}'
NO_MIGRATIONS='{"postgres":[],"clickhouse":[]}'
STEADY_PLAN="$(printf '%s' "$PLAN_BODY" | jq -c '.images = [] | .services = []')"
[ -z "$(drift_fields "$STEADY_PLAN" "$STEADY_FACTS" "$NO_MIGRATIONS")" ] \
  && ok "an unchanged stack shows no drift" \
  || bad "an unchanged stack shows no drift: [$(drift_fields "$STEADY_PLAN" "$STEADY_FACTS" "$NO_MIGRATIONS")]"

OLD_FACTS='{"expected":{"backend":"h-new","postgres":"h-pg"},"hashes":{"backend":"h-old","postgres":"h-pg"},"images":{"backend":"repo/app@sha256:aaa","postgres":"pg@sha256:1"}}'
[ "$(drift_fields "$PLAN_BODY" "$OLD_FACTS" "$NO_MIGRATIONS")" = "" ] \
  && ok "a plan whose past state still holds shows no drift" \
  || bad "a plan whose past state still holds shows no drift: [$(drift_fields "$PLAN_BODY" "$OLD_FACTS" "$NO_MIGRATIONS")]"

MOVED_FACTS='{"expected":{"backend":"h-new","postgres":"h-pg"},"hashes":{"backend":"h-old","postgres":"h-pg"},"images":{"backend":"repo/app@sha256:bbb","postgres":"pg@sha256:1"}}'
[ "$(drift_fields "$PLAN_BODY" "$MOVED_FACTS" "$NO_MIGRATIONS")" = "images" ] \
  && ok "a row already running the planned image is image drift" \
  || bad "a row already running the planned image is image drift: [$(drift_fields "$PLAN_BODY" "$MOVED_FACTS" "$NO_MIGRATIONS")]"

# A row the plan called `create` must still have no container; one it called
# `recreate` must still be the old definition.
CREATE_PLAN="$(printf '%s' "$PLAN_BODY" | jq -c '.images = [] | .services = [{"service": "backend", "action": "create"}]')"
[ "$(drift_fields "$CREATE_PLAN" "$STEADY_FACTS" "$NO_MIGRATIONS")" = "services" ] \
  && ok "a created row that already exists is drift" \
  || bad "a created row that already exists is drift: [$(drift_fields "$CREATE_PLAN" "$STEADY_FACTS" "$NO_MIGRATIONS")]"

RECREATE_PLAN="$(printf '%s' "$PLAN_BODY" | jq -c '.images = [] | .services = [{"service": "backend", "action": "recreate"}]')"
[ "$(drift_fields "$RECREATE_PLAN" "$STEADY_FACTS" "$NO_MIGRATIONS")" = "services" ] \
  && ok "a recreated row that already carries the new definition is drift" \
  || bad "a recreated row that already carries the new definition is drift"

ORPHAN_FACTS='{"expected":{"postgres":"h-pg"},"hashes":{"postgres":"h-pg","ghost":"h-ghost"},"images":{"postgres":"pg@sha256:1","ghost":"x@sha256:1"}}'
REMNANT_PLAN="$(printf '%s' "$PLAN_BODY" | jq -c '.images = [] | .services = []')"
[ "$(drift_fields "$REMNANT_PLAN" "$ORPHAN_FACTS" "$NO_MIGRATIONS")" = "services" ] \
  && ok "a container the model does not declare is drift" \
  || bad "a container the model does not declare is drift: [$(drift_fields "$REMNANT_PLAN" "$ORPHAN_FACTS" "$NO_MIGRATIONS")]"

# Pending migrations are part of the plan: applying a database that moved on
# would run a set nobody approved.
PENDING='{"postgres":["20261221000000_add"],"clickhouse":[]}'
[ "$(drift_fields "$STEADY_PLAN" "$STEADY_FACTS" "$PENDING")" = "migrations" ] \
  && ok "a changed migration set is drift" \
  || bad "a changed migration set is drift: [$(drift_fields "$STEADY_PLAN" "$STEADY_FACTS" "$PENDING")]"

# 10. The env render stays one transform: KEY=VALUE lines, newlines escaped,
#     the file private, the umask restored, a refused render harmless.
SECRET_JSON='{"APP_KEY":"plain","MULTI":"line1\nline2"}'
before_umask="$(umask)"
render_env_file "$SECRET_JSON" "$TMP/.env"
[ "$(umask)" = "$before_umask" ] && ok "the env render restores the caller's umask" \
  || bad "the env render restores the caller's umask: $(umask) != $before_umask"
grep -qxF 'APP_KEY=plain' "$TMP/.env" && ok "the env render writes KEY=VALUE lines" \
  || bad "the env render writes KEY=VALUE lines"
grep -qxF 'MULTI=line1\nline2' "$TMP/.env" && ok "the env render escapes newlines" \
  || bad "the env render escapes newlines"
[ "$(ls -l "$TMP/.env" | cut -c1-10)" = "-rw-------" ] && ok "the env render keeps the secret private" \
  || bad "the env render keeps the secret private: $(ls -l "$TMP/.env" | cut -c1-10)"
printf 'KEEP=1\n' >"$TMP/probe.env"
if (render_env_file "" "$TMP/probe.env") >/dev/null 2>&1; then
  bad "an empty secret is refused"
else
  ok "an empty secret is refused"
fi
[ "$(cat "$TMP/probe.env")" = "KEEP=1" ] && ok "a refused render leaves the previous file in place" \
  || bad "a refused render leaves the previous file in place"

if [ "$failures" -eq 0 ]; then
  echo "all apply tests passed"
else
  echo "$failures apply test(s) failed" >&2
  exit 1
fi