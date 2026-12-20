#!/usr/bin/env bash
# Behaviour tests for the release plan contract (ADR-094).
#
# The contract under test: a plan is canonical JSON addressed by its own
# sha256, a plan id is stable across key order but changes with content, and an
# approval is rejectable for expiry, state drift and replay. Pure bash + jq: no
# docker, no AWS, no network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$SCRIPT_DIR/../scripts/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

INSTALL_DIR="$TMP"
export INSTALL_DIR

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

source "$LIB"

# The "still valid" fixtures must stay in the future for as long as this test
# exists: a literal near-term date turns the suite red months later for a reason
# unrelated to the code under test.
CREATE_AT="2026-12-19T00:00:00Z"
EXPIRE_AT="2099-01-01T00:00:00Z"
IMAGES='[{"service":"backend","from":"repo/app@sha256:aaa","to":"repo/app@sha256:bbb"}]'
SERVICES='[{"service":"backend","action":"recreate"}]'
MIGRATIONS='{"postgres":["20261219000000_add"],"clickhouse":["20261219000000"]}'
ENV='[{"key":"POSTGRES_USER","services":["postgres","backend"]}]'

make_plan() { # CREATED EXPIRES SERVICES
  release_plan_json "$1" "$2" "$IMAGES" "$3" "$MIGRATIONS" "$ENV"
}

# 1. Plan generation: schemaVersion 1, the four fact groups, canonical bytes.
PLAN="$(make_plan "$CREATE_AT" "$EXPIRE_AT" "$SERVICES")"
result="$(printf '%s' "$PLAN" | jq -r '[.schemaVersion, (has("images")), (has("services")), (has("migrations")), (has("env"))] | @csv')"
[ "$result" = '1,true,true,true,true' ] && ok "plan carries the schemaVersion 1 fields" \
  || bad "plan carries the schemaVersion 1 fields: $result"
case "$PLAN" in
  *' '*) bad "plan is canonical (no whitespace)" ;;
  *) ok "plan is canonical (no whitespace)" ;;
esac

# 2. A plan id is 64 lowercase hex characters.
PLAN_ID="$(plan_id_of_text "$PLAN")"
case "$PLAN_ID" in
  *[!0-9a-f]*) bad "plan id is 64 lowercase hex characters: $PLAN_ID" ;;
  *) [ "${#PLAN_ID}" -eq 64 ] && ok "plan id is 64 lowercase hex characters" \
       || bad "plan id is 64 lowercase hex characters: $PLAN_ID" ;;
esac

# 3. Key order does not change the id; content does.
REORDERED="$(printf '%s' "$PLAN" | jq -c '{env: .env, migrations: .migrations, services: .services, images: .images, expiresAt: .expiresAt, createdAt: .createdAt, schemaVersion: .schemaVersion}')"
REORDERED_ID="$(plan_id_of_text "$REORDERED")"
[ "$PLAN_ID" = "$REORDERED_ID" ] && ok "key order does not change the plan id" \
  || bad "key order does not change the plan id: $PLAN_ID vs $REORDERED_ID"
CHANGED_ID="$(plan_id_of_text "$(make_plan "$CREATE_AT" "$EXPIRE_AT" '[{"service":"backend","action":"noop"}]')")"
[ "$PLAN_ID" != "$CHANGED_ID" ] && ok "changed content changes the plan id" \
  || bad "changed content changes the plan id"

# 4. The stored file round-trips to its own id.
STORED_ID="$(write_release_plan "$PLAN")"
PLAN_FILE="$(plan_file_for_id "$STORED_ID")"
[ -f "$PLAN_FILE" ] && ok "plan file is written under release-notes/" \
  || bad "plan file is written under release-notes/"
[ "$(plan_id_of_file "$PLAN_FILE")" = "$STORED_ID" ] && ok "stored plan hashes to its id" \
  || bad "stored plan hashes to its id"
[ "$(sha256_text <"$PLAN_FILE")" = "$STORED_ID" ] && ok "the stored bytes are canonical" \
  || bad "the stored bytes are canonical"

# 5. Expiry is a hard refusal: past is expired, future is not.
EXPIRED_PLAN="$(make_plan "2020-01-01T00:00:00Z" "2020-01-02T00:00:00Z" "$SERVICES")"
EXPIRED_ID="$(write_release_plan "$EXPIRED_PLAN")"
plan_is_expired "$(plan_file_for_id "$EXPIRED_ID")"
[ "$?" -eq 0 ] && ok "a past expiresAt is expired" || bad "a past expiresAt is expired"
plan_is_expired "$PLAN_FILE"
[ "$?" -eq 1 ] && ok "a future expiresAt is still valid" || bad "a future expiresAt is still valid"

# 6. State drift is a body mismatch, not a timestamp mismatch.
plan_body_matches="$( [ "$(plan_body_of_file "$PLAN_FILE")" = "$(plan_body_of_text "$PLAN")" ] && echo yes || echo no )"
[ "$plan_body_matches" = "yes" ] && ok "identical facts match" || bad "identical facts match"
DRIFT_PLAN="$(make_plan "$CREATE_AT" "$EXPIRE_AT" '[{"service":"backend","action":"create"}]')"
[ "$(plan_body_of_file "$PLAN_FILE")" != "$(plan_body_of_text "$DRIFT_PLAN")" ] \
  && ok "changed service actions are state drift" || bad "changed service actions are state drift"

# 7. Validation accepts a valid plan and rejects an expired one.
validate_output="$(
  INSTALL_DIR="$TMP" bash -c 'source "$1"; validate_release_plan "$2"' _ "$LIB" "$STORED_ID"
)"
[ "$validate_output" = "$PLAN_FILE" ] && ok "a valid plan passes validation" \
  || bad "a valid plan passes validation: $validate_output"
if (INSTALL_DIR="$TMP" bash -c 'source "$1"; validate_release_plan "$2"' _ "$LIB" "$EXPIRED_ID") >/dev/null 2>&1; then
  bad "an expired plan is rejected"
else
  ok "an expired plan is rejected"
fi

# 8. A plan id is single-use once the event log records it.
printf '{"planId":"%s"}\n' "$STORED_ID" >"$TMP/deploy-events.jsonl"
plan_is_executed "$STORED_ID"
[ "$?" -eq 0 ] && ok "recorded plan is executed" || bad "recorded plan is executed"
plan_is_executed "$(printf '%064d' 0 | tr 0 f)"
[ "$?" -eq 1 ] && ok "unrecorded plan is not executed" || bad "unrecorded plan is not executed"
if (INSTALL_DIR="$TMP" bash -c 'source "$1"; validate_release_plan "$2"' _ "$LIB" "$STORED_ID") >/dev/null 2>&1; then
  bad "an executed plan is rejected (replay)"
else
  ok "an executed plan is rejected (replay)"
fi

# 9. A tampered file no longer matches its id.
TAMPERED="$TMP/tampered.json"
jq '.services = []' "$PLAN_FILE" >"$TAMPERED"
cp "$TAMPERED" "$PLAN_FILE"
if (INSTALL_DIR="$TMP" bash -c 'source "$1"; validate_release_plan "$2"' _ "$LIB" "$STORED_ID") >/dev/null 2>&1; then
  bad "a tampered plan file is rejected"
else
  ok "a tampered plan file is rejected"
fi

# 10. Approval is an external signal: required means both fields, an explicit
#    false means no approval block, and a host that declares nothing defaults
#    to required (fail closed).
cat >"$TMP/env-required.json" <<'JSON'
{"approvalRequired": true}
JSON
cat >"$TMP/env-default.json" <<'JSON'
{"secretId": "app/prod/env"}
JSON
cat >"$TMP/env-open.json" <<'JSON'
{"approvalRequired": false}
JSON
if (source "$LIB"; DEPLOY_APPROVED_BY= DEPLOY_APPROVAL_REF= release_plan_approval "$TMP/env-required.json") \
  >/dev/null 2>&1; then
  bad "approvalRequired rejects a missing approval"
else
  ok "approvalRequired rejects a missing approval"
fi
approval="$(
  source "$LIB"
  DEPLOY_APPROVED_BY="alice" DEPLOY_APPROVAL_REF="run-42" release_plan_approval "$TMP/env-required.json"
)"
[ "$(printf '%s' "$approval" | jq -r '[.by, .ref, (.at | length > 0)] | @csv')" = '"alice","run-42",true' ] \
  && ok "approval records by, ref and at" || bad "approval records by, ref and at: $approval"
if (source "$LIB"; DEPLOY_APPROVED_BY= DEPLOY_APPROVAL_REF= release_plan_approval "$TMP/env-default.json") \
  >/dev/null 2>&1; then
  bad "an undeclared approvalRequired fails closed"
else
  ok "an undeclared approvalRequired fails closed"
fi
approval="$(
  source "$LIB"
  release_plan_approval "$TMP/env-open.json"
)"
[ -z "$approval" ] && ok "an explicit approvalRequired false opts out" \
  || bad "an explicit approvalRequired false opts out: $approval"

# 11. The approved plan, not the caller, decides the images apply pins.
write_release_plan "$PLAN" >/dev/null
cp "$PLAN_FILE" "$TMP/plan.json"
write_plan_override "$TMP/plan.json" "$TMP/override.yml" && ok "an image change renders an override" \
  || bad "an image change renders an override"
result="$(awk -F'"' '/image:/{print $2; exit}' "$TMP/override.yml" 2>/dev/null || true)"
[ "$result" = "repo/app@sha256:bbb" ] && ok "override pins the approved target" \
  || bad "override pins the approved target: $result"
result="$(plan_image_writes "$TMP/plan.json" | cut -f1,2 | tr '\t' '|')"
[ "$result" = "backendImageTag|repo/app@sha256:bbb" ] && ok "write-back maps the service to its config key" \
  || bad "write-back maps the service to its config key: $result"
# The override has to be a compose file, not a string that merely contains the
# right digest: `services:` must be a mapping key on its own line. Concatenating
# the key with the first service produced `services:  backend:` and compose
# refused to parse the file, which only surfaces on a plan that changes an image.
result="$(head -n 1 "$TMP/override.yml")"
[ "$result" = "services:" ] && ok "the override opens with the services mapping key" \
  || bad "the override opens with the services mapping key: $result"
result="$(grep -c '^    image: "repo/app@sha256:bbb"$' "$TMP/override.yml")"
[ "$result" = "1" ] && ok "the override pins one image line per planned service" \
  || bad "the override pins one image line per planned service: $result"

# 12. The notification summary is one machine-readable line of counts; the full
#     plan stays in the event log and the SSM output (ADR-094 amendment B).
SUMMARY_ID="$(plan_id_of_text "$PLAN")"
SUMMARY="$(deploy_summary_json "$PLAN" "$SUMMARY_ID" '[{"service":"backend","container":"c1","from":"a","to":"b"}]')"
result="$(printf '%s\n' "$SUMMARY" | wc -l | tr -d ' ')"
[ "$result" = "1" ] && ok "the deploy summary is a single line" \
  || bad "the deploy summary is a single line: $result"
result="$(printf '%s' "$SUMMARY" | jq -r '[.planId, (.recreated | join(",")), .images, .migrations.postgres, .migrations.clickhouse, .envKeys] | @csv')"
[ "$result" = "\"$SUMMARY_ID\",\"backend\",1,1,1,1" ] && ok "the summary carries the planId and the counts" \
  || bad "the summary carries the planId and the counts: $result"
result="$(printf '%s' "$SUMMARY" | jq -r 'has("env") or has("services")')"
[ "$result" = "false" ] && ok "the summary carries no per-key env listing" \
  || bad "the summary carries no per-key env listing: $result"

# 13. A drift refusal names the changed fact groups, unquoted (ADR-094 发现 4).
APPROVED_BODY='{"images":[],"services":[],"migrations":{"postgres":[],"clickhouse":[]},"env":[]}'
DRIFTED_BODY='{"images":[],"services":[{"service":"backend","action":"recreate"}],"migrations":{"postgres":[],"clickhouse":[]},"env":[{"key":"APP_KEY","services":["backend"]}]}'
result="$(plan_changed_fields "$APPROVED_BODY" "$DRIFTED_BODY")"
[ "$result" = "services env" ] && ok "drift names the changed fields unquoted" \
  || bad "drift names the changed fields unquoted: [$result]"
result="$(plan_changed_fields "$APPROVED_BODY" "$APPROVED_BODY")"
[ -z "$result" ] && ok "identical bodies name no field" \
  || bad "identical bodies name no field: [$result]"

# 14. The env render is one transform shared with render-env.sh (ADR-094 补记 C):
#     KEY=VALUE lines, newlines escaped, the file private, the umask restored.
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

# 15. The hash model inlines the resolved env: `config --hash` hashes before
#     env_file resolution while the container label carries the resolved value,
#     so env_file services would never compare equal (R113-02).
OVERLAY_MODEL='{"services":{"backend":{"environment":{"A":"1","Q":"a:b\"c"}},"caddy":{}}}'
OVERLAY="$(env_normalized_overlay "$OVERLAY_MODEL")"
printf '%s\n' "$OVERLAY" | grep -qxF '    env_file: !reset []' \
  && ok "the overlay drops every env_file" || bad "the overlay drops every env_file"
result="$(printf '%s\n' "$OVERLAY" | grep -c '^    environment:$' || true)"
[ "$result" = "1" ] && ok "the overlay inlines only the services that carry env" \
  || bad "the overlay inlines only the services that carry env: $result"
printf '%s\n' "$OVERLAY" | grep -qxF '      "Q": "a:b\"c"' \
  && ok "the overlay quotes values YAML-safely" || bad "the overlay quotes values YAML-safely"

# 16. A failed or empty secret never destroys the rendered .env (R113-01).
mkdir -p "$TMP/bin-fail"
cat >"$TMP/bin-fail/aws" <<'STUB'
#!/usr/bin/env bash
exit 254
STUB
chmod +x "$TMP/bin-fail/aws"
cat >"$TMP/secret-config.json" <<'JSON'
{"region": "us-east-1", "secretId": "app/prod/env"}
JSON
printf 'KEEP=1\n' >"$TMP/probe.env"
if (
  ENV_CONFIG="$TMP/secret-config.json" AWS_REGION=us-east-1 PATH="$TMP/bin-fail:$PATH" \
    load_env_secret
) >/dev/null 2>&1; then
  bad "a failed secret read aborts the run"
else
  ok "a failed secret read aborts the run"
fi
printf 'KEEP=1\n' >"$TMP/probe.env"
if (render_env_file "" "$TMP/probe.env") >/dev/null 2>&1; then
  bad "an empty secret is refused"
else
  ok "an empty secret is refused"
fi
[ "$(cat "$TMP/probe.env")" = "KEEP=1" ] && ok "a refused render leaves the previous .env in place" \
  || bad "a refused render leaves the previous .env in place"
result="$(find "$TMP" -maxdepth 1 -name 'probe.env.*' | wc -l | tr -d ' ')"
[ "$result" = "0" ] && ok "a refused render leaves no temporary file behind" \
  || bad "a refused render leaves no temporary file behind: $result"

if [ "$failures" -eq 0 ]; then
  echo "all release plan tests passed"
else
  echo "$failures release plan test(s) failed" >&2
  exit 1
fi