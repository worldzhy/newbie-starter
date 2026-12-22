#!/usr/bin/env bash
# Behaviour tests for the instance side of the release contract (devbie
# ADR-098 D1/D4, ADR-101 D3).
#
# The contract under test: a release is an immutable bundle of six members
# identified by the sha256 of its own `members.json` file list, so the instance
# recomputes the same id and then verifies each listed member against its
# `sha256`; `--apply` refuses a bundle whose list does not hash to the requested
# id, one missing a listed member, one assembled for another environment, and one
# whose approval the caller did not bring (the host's policy or the bundle's,
# whichever is stricter). Fetching, rendering and packing are CI's job, so
# nothing here renders or packs.
#
# Pure bash + jq: no docker, no AWS, no network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$SCRIPT_DIR/../scripts/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

INSTALL_DIR="$TMP/install"
mkdir -p "$INSTALL_DIR"
ENVIRONMENT=staging
AWS_REGION=us-east-1
export INSTALL_DIR ENVIRONMENT AWS_REGION

failures=0
ok() { echo "ok - $1"; }
bad() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

source "$LIB"

COMPOSE_FIXTURE='name: demo
services:
  backend:
    image: repo/app@sha256:aaa
  postgres-migrate:
    image: repo/app@sha256:aaa
    restart: "no"
'
CADDY_FIXTURE='demo.example.com {
	respond "ok" 200
}
'
KEYS_FIXTURE='{
  "services": {
    "backend": ["APP_KEY"]
  }
}
'
MANIFEST_FIXTURE='{
  "schemaVersion": 1,
  "environment": "staging",
  "approvalRequired": false,
  "images": [{ "service": "backend", "image": "repo/app@sha256:aaa" }],
  "runtimeImages": [{ "name": "engine", "image": "repo/engine@sha256:bbb" }],
  "migrations": { "postgres": [], "clickhouse": [] },
  "env": [{ "key": "APP_KEY", "services": ["backend"] }]
}
'
RUNTIME_IMAGES_FIXTURE='{
  "engine": "repo/engine@sha256:bbb"
}
'

# make_bundle DIR — write the six members the way CI packs them and echo the id.
# The file list is written last: it covers the content members, and the id is the
# digest of the list itself (ADR-101 D3).
write_file_list() {
  local dir="$1" path
  (
    cd "$dir" || exit 1
    for path in Caddyfile compose.yml env.keys.json release.json runtime-images.json; do
      printf '%s\t%s\n' "$path" "$(sha256_file "$path")"
    done
  ) | jq -Rcs '
      split("\n") | map(select(length > 0) | split("\t")) | sort_by(.[0])
      | {schemaVersion: 2, files: map({path: .[0], sha256: .[1]})}' >"$dir/members.json"
}

make_bundle() {
  local dir="$1"
  mkdir -p "$dir"
  printf '%s' "$COMPOSE_FIXTURE" >"$dir/compose.yml"
  printf '%s' "$CADDY_FIXTURE" >"$dir/Caddyfile"
  printf '%s' "$KEYS_FIXTURE" >"$dir/env.keys.json"
  printf '%s' "$MANIFEST_FIXTURE" >"$dir/release.json"
  printf '%s' "$RUNTIME_IMAGES_FIXTURE" >"$dir/runtime-images.json"
  write_file_list "$dir"
  release_id_of_dir "$dir"
}

# reseal DIR — pack an edited fixture again, the way CI would, and echo the id.
reseal() {
  write_file_list "$1"
  release_id_of_dir "$1"
}

BUNDLE="$TMP/bundle"
RELEASE_ID="$(make_bundle "$BUNDLE")"

# 1. The instance recomputes the id from the bytes it fetched, and any member
#    that changed afterwards no longer hashes to it.
[ "$(release_id_of_dir "$BUNDLE")" = "$RELEASE_ID" ] && ok "a bundle hashes to its own id" \
  || bad "a bundle hashes to its own id: $(release_id_of_dir "$BUNDLE") != $RELEASE_ID"

TAMPERED="$TMP/tampered"
make_bundle "$TAMPERED" >/dev/null
printf 'name: other\n' >"$TAMPERED/compose.yml"
# The identity is the file list, so editing a member keeps the id and is caught
# by that member's own digest instead (ADR-101 D3).
[ "$(release_id_of_dir "$TAMPERED")" = "$RELEASE_ID" ] \
  && ok "an edited member keeps the id, because the list is the identity" \
  || bad "an edited member keeps the id, because the list is the identity"
if (verify_bundle_members "$TAMPERED") >/dev/null 2>&1; then
  bad "an edited member fails its own digest"
else
  ok "an edited member fails its own digest"
fi

LIST_EDIT="$TMP/list-edit"
make_bundle "$LIST_EDIT" >/dev/null
jq '.files |= .[1:]' "$LIST_EDIT/members.json" >"$LIST_EDIT/members.json.next"
mv -f "$LIST_EDIT/members.json.next" "$LIST_EDIT/members.json"
[ "$(release_id_of_dir "$LIST_EDIT")" != "$RELEASE_ID" ] \
  && ok "an edited file list is a different release" \
  || bad "an edited file list is a different release"

MISSING="$TMP/missing"
make_bundle "$MISSING" >/dev/null
rm -f "$MISSING/release.json"
[ "$(release_id_of_dir "$MISSING")" = "$RELEASE_ID" ] \
  && ok "a bundle missing a member still has the id it was packed as" \
  || bad "a bundle missing a member still has the id it was packed as"
if (verify_bundle_members "$MISSING") >/dev/null 2>&1; then
  bad "a bundle missing a listed member is refused"
else
  ok "a bundle missing a listed member is refused"
fi

# 2. A valid bundle passes validation; the three identity refusals do not.
(validate_release_bundle "$RELEASE_ID" "$BUNDLE") >/dev/null 2>&1 \
  && ok "a valid bundle passes validation" || bad "a valid bundle passes validation"

if (validate_release_bundle "$RELEASE_ID" "$TAMPERED") >/dev/null 2>&1; then
  bad "a bundle that does not hash to the id is refused"
else
  ok "a bundle that does not hash to the id is refused"
fi

if (validate_release_bundle "$(printf '0%.0s' {1..64})" "$BUNDLE") >/dev/null 2>&1; then
  bad "a release id nobody packed is refused"
else
  ok "a release id nobody packed is refused"
fi

OTHER_ENV="$TMP/other-env"
make_bundle "$OTHER_ENV" >/dev/null
jq '.environment = "production"' "$BUNDLE/release.json" >"$OTHER_ENV/release.json"
OTHER_ENV_ID="$(reseal "$OTHER_ENV")"
if (validate_release_bundle "$OTHER_ENV_ID" "$OTHER_ENV") >/dev/null 2>&1; then
  bad "a bundle assembled for another environment is refused"
else
  ok "a bundle assembled for another environment is refused"
fi

UNKNOWN_SCHEMA="$TMP/unknown-schema"
make_bundle "$UNKNOWN_SCHEMA" >/dev/null
jq '.schemaVersion = 2' "$BUNDLE/release.json" >"$UNKNOWN_SCHEMA/release.json"
UNKNOWN_SCHEMA_ID="$(reseal "$UNKNOWN_SCHEMA")"
if (validate_release_bundle "$UNKNOWN_SCHEMA_ID" "$UNKNOWN_SCHEMA") >/dev/null 2>&1; then
  bad "an unknown release schemaVersion is refused"
else
  ok "an unknown release schemaVersion is refused"
fi

# A file list from a generation this host does not read is not a refusal: it is
# the signal to hand the scripts over (ADR-101 D3).
OLDER_LIST="$TMP/older-list"
make_bundle "$OLDER_LIST" >/dev/null
jq '.schemaVersion = 1' "$OLDER_LIST/members.json" >"$OLDER_LIST/members.json.next"
mv -f "$OLDER_LIST/members.json.next" "$OLDER_LIST/members.json"
if (bundle_generation_supported "$OLDER_LIST"); then
  bad "a file list from another generation is not supported here"
else
  ok "a file list from another generation is not supported here"
fi
(bundle_generation_supported "$BUNDLE") >/dev/null 2>&1 \
  && ok "the file list this host reads is supported" || bad "the file list this host reads is supported"

if (validate_release_bundle "not-a-release-id" "$BUNDLE") >/dev/null 2>&1; then
  bad "a malformed release id is refused"
else
  ok "a malformed release id is refused"
fi

# 3. Approval is decided by the host's policy and the bundle's, the stricter
#    winning: a bundle can demand approval, never waive the host's.
HOST_APPROVAL_REQUIRED=false
[ -z "$(DEPLOY_APPROVED_BY= DEPLOY_APPROVAL_REF= release_bundle_approval "$BUNDLE")" ] \
  && ok "a release nobody requires approval for yields no approval block" \
  || bad "a release nobody requires approval for yields no approval block"

APPROVAL_BUNDLE="$TMP/approval-bundle"
make_bundle "$APPROVAL_BUNDLE" >/dev/null
jq '.approvalRequired = true' "$BUNDLE/release.json" >"$APPROVAL_BUNDLE/release.json"
reseal "$APPROVAL_BUNDLE" >/dev/null
if (DEPLOY_APPROVED_BY= DEPLOY_APPROVAL_REF= release_bundle_approval "$APPROVAL_BUNDLE") >/dev/null 2>&1; then
  bad "a release that requires approval rejects a missing approval"
else
  ok "a release that requires approval rejects a missing approval"
fi

if (HOST_APPROVAL_REQUIRED=true DEPLOY_APPROVED_BY= DEPLOY_APPROVAL_REF= release_bundle_approval "$BUNDLE") \
  >/dev/null 2>&1; then
  bad "the host's approval policy cannot be waived by the bundle"
else
  ok "the host's approval policy cannot be waived by the bundle"
fi

approval="$(DEPLOY_APPROVED_BY="alice" DEPLOY_APPROVAL_REF="run-42" release_bundle_approval "$APPROVAL_BUNDLE")"
[ "$(printf '%s' "$approval" | jq -r '[.by, .ref, (.at | length > 0)] | @csv')" = '"alice","run-42",true' ] \
  && ok "approval records by, ref and at" || bad "approval records by, ref and at: $approval"

HOST_APPROVAL_REQUIRED=false

# 4. The secret digest drops key order and covers values, so it can tell "the
#    secret changed but was never applied" apart from "nothing changed".
ENV_SECRET_JSON='{"APP_KEY":"one","OTHER":"two"}'
DIGEST_A="$(secret_digest)"
ENV_SECRET_JSON='{"OTHER":"two","APP_KEY":"one"}'
[ "$(secret_digest)" = "$DIGEST_A" ] && ok "the secret digest ignores key order" \
  || bad "the secret digest ignores key order"
ENV_SECRET_JSON='{"OTHER":"two","APP_KEY":"changed"}'
[ "$(secret_digest)" != "$DIGEST_A" ] && ok "the secret digest covers values" \
  || bad "the secret digest covers values"
ENV_SECRET_JSON='{"APP_KEY":"one","OTHER":"two","RELEASE_BUCKET":"bucket"}'
[ "$(secret_keys_json)" = '["APP_KEY","OTHER","RELEASE_BUCKET"]' ] && ok "the secret key set is sorted" \
  || bad "the secret key set is sorted: $(secret_keys_json)"

# 5. A key the release declares but the secret lacks fails before convergence:
#    compose would otherwise interpolate it as an empty string.
(verify_env_keys_complete "$BUNDLE") >/dev/null 2>&1 \
  && ok "a complete secret passes the env key check" || bad "a complete secret passes the env key check"
ENV_SECRET_JSON='{"OTHER":"two"}'
if (verify_env_keys_complete "$BUNDLE") >/dev/null 2>&1; then
  bad "a secret missing a declared key is refused"
else
  ok "a secret missing a declared key is refused"
fi
ENV_SECRET_JSON='{"APP_KEY":"one","RELEASE_BUCKET":"bucket"}'

# 6. Fetching is `apply`'s first step and fails before the host changes.
mkdir -p "$TMP/bin" "$TMP/fake-bucket/releases/${RELEASE_ID}"
cp "$BUNDLE"/* "$TMP/fake-bucket/releases/${RELEASE_ID}/"
cat >"$TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
# Stand-in for `aws s3 cp`: copy "$FAKE_BUCKET_ROOT/<key>" to the last argument.
uri=""
for arg in "$@"; do
  case "$arg" in s3://*) uri="$arg" ;; esac
done
dest="${*: -1}"
key="${uri#s3://}"
cp "$FAKE_BUCKET_ROOT/${key#*/}" "$dest" 2>/dev/null || exit 254
STUB
chmod +x "$TMP/bin/aws"

FETCHED="$TMP/fetched"
mkdir -p "$FETCHED"
(export FAKE_BUCKET_ROOT="$TMP/fake-bucket"; PATH="$TMP/bin:$PATH" fetch_release_bundle "$RELEASE_ID" "$FETCHED") \
  >/dev/null 2>&1 \
  && ok "the bundle is fetched from the release bucket" || bad "the bundle is fetched from the release bucket"
[ "$(release_id_of_dir "$FETCHED")" = "$RELEASE_ID" ] \
  && ok "the fetched bytes hash to the requested id" || bad "the fetched bytes hash to the requested id"

rm -f "$TMP/fake-bucket/releases/${RELEASE_ID}/env.keys.json"
if (export FAKE_BUCKET_ROOT="$TMP/fake-bucket"; PATH="$TMP/bin:$PATH" fetch_release_bundle "$RELEASE_ID" "$TMP/fetched") \
  >/dev/null 2>&1; then
  bad "a bundle with a missing member is not fetched"
else
  ok "a bundle with a missing member is not fetched"
fi
if (ENV_SECRET_JSON='{"APP_KEY":"one"}' fetch_release_bundle "$RELEASE_ID" "$TMP/fetched") >/dev/null 2>&1; then
  bad "a secret without RELEASE_BUCKET cannot fetch"
else
  ok "a secret without RELEASE_BUCKET cannot fetch"
fi
cp "$BUNDLE/env.keys.json" "$TMP/fake-bucket/releases/${RELEASE_ID}/env.keys.json"

# 7. The applied bundle replaces the install root's artifacts in one go.
printf 'old\n' >"$INSTALL_DIR/compose.yml"
land_release_bundle "$BUNDLE" >/dev/null 2>&1 || bad "the bundle is landed"
cmp -s "$INSTALL_DIR/compose.yml" "$BUNDLE/compose.yml" \
  && ok "landing replaces the install root's compose.yml" || bad "landing replaces the install root's compose.yml"
landed=0
for member in "$BUNDLE"/*; do
  [ -f "$INSTALL_DIR/$(basename "$member")" ] && landed=$((landed + 1))
done
[ "$landed" -eq 6 ] && ok "landing writes all six bundle members" || bad "landing writes all six bundle members: $landed"

# 8. A replay of the deployed release is not a rollback; a superseded id is, and
#    it is recorded rather than refused (ADR-098 D4, R114-08).
rm -f "$INSTALL_DIR/deployed.json" "$INSTALL_DIR/events.jsonl"
[ "$(release_apply_kind "$RELEASE_ID")" = "apply" ] && ok "the first release is an apply" \
  || bad "the first release is an apply: $(release_apply_kind "$RELEASE_ID")"

printf '{"releaseId":"%s"}\n' "$RELEASE_ID" >"$INSTALL_DIR/deployed.json"
[ "$(release_apply_kind "$RELEASE_ID")" = "replay" ] && ok "the deployed release is a replay" \
  || bad "the deployed release is a replay: $(release_apply_kind "$RELEASE_ID")"

SUPERSEDED='1111111111111111111111111111111111111111111111111111111111111111'
TAIL='2222222222222222222222222222222222222222222222222222222222222222'
printf '{"releaseId":"%s"}\n' "$TAIL" >"$INSTALL_DIR/deployed.json"
printf '{"releaseId":"%s","kind":"apply"}\n' "$SUPERSEDED" >"$INSTALL_DIR/events.jsonl"
[ "$(release_apply_kind "$SUPERSEDED")" = "rollback" ] && ok "a superseded id that ran before is a rollback" \
  || bad "a superseded id that ran before is a rollback: $(release_apply_kind "$SUPERSEDED")"

NEVER_RAN='3333333333333333333333333333333333333333333333333333333333333333'
[ "$(release_apply_kind "$NEVER_RAN")" = "apply" ] && ok "an id that never ran is a new release" \
  || bad "an id that never ran is a new release: $(release_apply_kind "$NEVER_RAN")"

# 9. `deployed.json` records facts: the container id per row, the secret digest at
#    the top, and no artifacts block (the release id carries the identity).
cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  inspect) echo "${STUB_IMAGE:-repo/app@sha256:aaa}" ;;
  pull)
    [ "${DOCKER_PULL_FAILS:-0}" = "1" ] && exit 1
    [ -n "${DOCKER_PULL_LOG:-}" ] && printf '%s\n' "${2:-}" >>"$DOCKER_PULL_LOG"
    ;;
esac
exit 0
STUB
cat >"$TMP/bin/compose" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"ps -a --services"*) printf '%s\n' backend ;;
  *"ps -aq"*) echo "cid-backend" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker" "$TMP/bin/compose"
ENV_SECRET_JSON='{"APP_KEY":"one","RELEASE_BUCKET":"bucket"}'
(
  export PATH="$TMP/bin:$PATH"
  COMPOSE="$TMP/bin/compose"
  write_deployed_state "$RELEASE_ID"
) >/dev/null 2>&1 || bad "the deployed state is written"
[ "$(jq -r '.releaseId' "$INSTALL_DIR/deployed.json")" = "$RELEASE_ID" ] \
  && ok "deployed.json records the release id" || bad "deployed.json records the release id"
[ "$(jq -r '.services.backend.container' "$INSTALL_DIR/deployed.json")" = "cid-backend" ] \
  && ok "deployed.json records the container id per row" || bad "deployed.json records the container id per row"
[ "$(jq -r 'has("artifacts")' "$INSTALL_DIR/deployed.json")" = "false" ] \
  && ok "deployed.json carries no artifacts block" || bad "deployed.json carries no artifacts block"
[ "$(jq -r '.secretDigest' "$INSTALL_DIR/deployed.json")" = "$(secret_digest)" ] \
  && ok "deployed.json records the secret digest" || bad "deployed.json records the secret digest"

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

# 11. Runtime images ride the bundle (ADR-099 D2/D4): the file names the images
#     no row declares, `--apply` pulls every ref, and a pull that fails stops the
#     run instead of leaving an engine missing when the code first needs it.
[ "$(runtime_image_refs "$BUNDLE")" = "repo/engine@sha256:bbb" ] \
  && ok "the bundle names its runtime images" \
  || bad "the bundle names its runtime images: $(runtime_image_refs "$BUNDLE")"

EMPTY_RUNTIME="$TMP/empty-runtime"
mkdir -p "$EMPTY_RUNTIME"
printf '{}\n' >"$EMPTY_RUNTIME/runtime-images.json"
[ -z "$(runtime_image_refs "$EMPTY_RUNTIME")" ] \
  && ok "a release with no runtime image yields an empty list" \
  || bad "a release with no runtime image yields an empty list"

PULL_LOG="$TMP/pulled.txt"
(
  export PATH="$TMP/bin:$PATH" DOCKER_PULL_LOG="$PULL_LOG"
  prepull_runtime_images "$BUNDLE"
) >/dev/null 2>&1 || bad "the runtime images are pulled"
grep -qxF "repo/engine@sha256:bbb" "$PULL_LOG" 2>/dev/null \
  && ok "the runtime image is pulled by digest" || bad "the runtime image is pulled by digest"

if (
  export PATH="$TMP/bin:$PATH" DOCKER_PULL_FAILS=1
  prepull_runtime_images "$BUNDLE"
) >/dev/null 2>&1; then
  bad "a failed runtime pull is fatal"
else
  ok "a failed runtime pull is fatal"
fi

TAGGED="$TMP/tagged-runtime"
mkdir -p "$TAGGED"
printf '{"engine": "repo/engine:latest"}\n' >"$TAGGED/runtime-images.json"
if (prepull_runtime_images "$TAGGED") >/dev/null 2>&1; then
  bad "a tag in runtime-images.json is refused"
else
  ok "a tag in runtime-images.json is refused"
fi

if (prepull_runtime_images "$EMPTY_RUNTIME/missing") >/dev/null 2>&1; then
  bad "a release without runtime-images.json is refused"
else
  ok "a release without runtime-images.json is refused"
fi

# 12. The generation handover: a host whose scripts predate the file list takes
#     them from the parameter the release role writes, verifies the tarball
#     against that record, and re-execs the apply (ADR-101 D3).
HANDOVER_HOME="$TMP/handover"
mkdir -p "$HANDOVER_HOME/scripts" "$HANDOVER_HOME/bin"
cat >"$HANDOVER_HOME/scripts/deploy.sh" <<'STUB'
#!/usr/bin/env bash
# Records the re-exec instead of applying anything.
printf '%s %s\n' "$1" "$2" >"$HANDOVER_REEXEC"
STUB
chmod +x "$HANDOVER_HOME/scripts/deploy.sh"

HANDOVER_TAR="$TMP/host-scripts.tar.gz"
mkdir -p "$TMP/host-scripts-src"
# Not `deploy.sh`: that name is the re-exec target this test stubs below.
printf '#!/usr/bin/env bash\necho new\n' >"$TMP/host-scripts-src/lib.sh"
printf '#!/usr/bin/env bash\necho new\n' >"$TMP/host-scripts-src/probe.sh"
tar -czf "$HANDOVER_TAR" -C "$TMP/host-scripts-src" .
HANDOVER_SHA="$(sha256_file "$HANDOVER_TAR")"
mkdir -p "$HANDOVER_HOME/bucket/host-scripts"
cp "$HANDOVER_TAR" "$HANDOVER_HOME/bucket/host-scripts/${RELEASE_ID}.tar.gz"

cat >"$HANDOVER_HOME/bin/aws" <<'STUB'
#!/usr/bin/env bash
# Stand-in for the two calls the handover makes: `ssm get-parameter` and
# `s3 cp`. The record lives in $FAKE_PARAM, the objects under $FAKE_BUCKET_ROOT.
case "${1:-}" in
  --region) shift 2; set -- "$@" ;;
esac
case "${1:-}" in
  ssm)
    # `--query Parameter.Value --output text`: the record goes to stdout.
    printf '%s' "$FAKE_PARAM"
    ;;
  s3)
    uri=""
    for arg in "$@"; do
      case "$arg" in s3://*) uri="$arg" ;; esac
    done
    cp "$FAKE_BUCKET_ROOT/${uri#s3://*/}" "${*: -1}" 2>/dev/null || exit 254
    ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$HANDOVER_HOME/bin/aws"

handover() {
  # Run the handover against the fixture host; `exec` replaces this subshell.
  (
    INSTALL_DIR="$HANDOVER_HOME"
    APP_NAME=demo
    ENVIRONMENT=staging
    ENV_SECRET_JSON='{"RELEASE_BUCKET":"bucket"}'
    AWS_REGION=us-east-1
    SCRIPTS_INSTALLED_FROM_CHANNEL=0
    FAKE_BUCKET_ROOT="$HANDOVER_HOME/bucket"
    FAKE_PARAM="$1"
    HANDOVER_REEXEC="$TMP/reexec"
    export INSTALL_DIR APP_NAME ENVIRONMENT ENV_SECRET_JSON AWS_REGION FAKE_BUCKET_ROOT FAKE_PARAM HANDOVER_REEXEC
    PATH="$HANDOVER_HOME/bin:$PATH"
    source "$LIB"
    install_scripts_from_channel "$RELEASE_ID"
  ) >/dev/null 2>&1
}

rm -f "$TMP/reexec"
handover "{\"releaseId\":\"$RELEASE_ID\",\"s3Key\":\"host-scripts/${RELEASE_ID}.tar.gz\",\"sha256\":\"$HANDOVER_SHA\"}"
[ "$(cat "$TMP/reexec" 2>/dev/null)" = "--apply $RELEASE_ID" ] \
  && ok "a handover re-execs the apply with the same release" \
  || bad "a handover re-execs the apply with the same release: $(cat "$TMP/reexec" 2>/dev/null)"
grep -q 'echo new' "$HANDOVER_HOME/scripts/lib.sh" \
  && ok "a handover installs the scripts the record names" || bad "a handover installs the scripts the record names"

rm -f "$TMP/reexec"
handover "{\"releaseId\":\"$RELEASE_ID\",\"s3Key\":\"host-scripts/${RELEASE_ID}.tar.gz\",\"sha256\":\"$(printf '0%.0s' {1..64})\"}"
[ -f "$TMP/reexec" ] && bad "a tarball that does not hash to the record is refused" \
  || ok "a tarball that does not hash to the record is refused"

rm -f "$TMP/reexec"
handover "{\"releaseId\":\"$(printf '1%.0s' {1..64})\",\"s3Key\":\"host-scripts/${RELEASE_ID}.tar.gz\",\"sha256\":\"$HANDOVER_SHA\"}"
[ -f "$TMP/reexec" ] && bad "a record for another release is refused" \
  || ok "a record for another release is refused"

rm -f "$TMP/reexec"
handover ""
[ -f "$TMP/reexec" ] && bad "a missing record refuses instead of guessing" \
  || ok "a missing record refuses instead of guessing"

if [ "$failures" -eq 0 ]; then
  echo "all apply tests passed"
else
  echo "$failures apply test(s) failed" >&2
  exit 1
fi