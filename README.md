# newbie-basic-template

Backend project skeleton for the [newbie](https://github.com/worldzhy/devbie) framework (NestJS + Prisma). Framework runtime code ships as the `@devbie/newbie` npm package; modules are copied in from the `newbie-modules` registry by the CLI.

## Create a project

```bash
npx @devbie/newbie-cli create my-service
cd my-service
```

`create` copies this template and runs `git init`. Useful flags:

- `--template-ref <ref>` — scaffold from a specific git branch or tag (see Pinning below)
- `--template-path <dir>` — use a local template checkout (offline / development)
- `--no-git-init` — skip `git init`

## Install and start

```bash
npm install
cp .env.example .env        # fill in PRISMA_DATABASE_URL
npx prisma generate
npm run start:dev           # Swagger UI at /api
```

Enable modules from the registry at any time:

```bash
npx newbie modules              # interactive enable/disable
npx newbie modules add <module>
npx newbie doctor               # audit wiring / drift / env
```

## Updating the skeleton

The framework-managed skeleton files (`src/main.ts`, `tsconfig*.json`, `nest-cli.json`, `prisma.config.ts`, the `@@newbie-framework-start/end` block inside `prisma/schema.prisma`, and the framework deploy assets under `deploy/`) evolve with the template. To pull updates:

```bash
npx newbie template update            # apply the template version, then review with git diff
npx newbie template update --check    # CI gate: non-zero on drift
```

Business code — `src/application/`, `src/modules/`, your Prisma models outside the marker block, `.env` — is never touched.

## Production deploy assets (`deploy/`)

`deploy/` ships a reference single-host production stack (Docker Compose behind Caddy, S3 backups, CloudWatch metrics). One declaration describes it, and the files fall into three ownership classes:

- **Framework-synced** — `scripts/*.sh`, `stack.schema.json`: owned by this template and kept byte-identical in consuming projects via `newbie template update`; never edit them downstream.
- **Declaration** — `stack.yml` is the only hand-written description of what runs on the host (ADR-096 D1): one row per service, one edge per relation, environment differences as cells. `newbie create` ships a complete, deployable copy once and the host owns it afterwards; framework changes to rows arrive as PR patches.
- **Scaffold defaults** — `clickhouse/config.d/memory.xml`: copied by `create` but never synced; tune per host.
- **Host entry point** — `host/install-host.sh`: shipped once, host-owned (ADR-106). Zero arguments: it reads the identity from the instance's `App` / `Environment` tags, installs the release's host scripts from the `host-scripts` record, writes `env.config.json` when it is absent, and hands over to `deploy.sh --apply`. The apply job sends this file as its SSM payload, so a virgin instance needs no manual seeding; it creates no infrastructure (no instance, IAM, DNS, certificate or docker).
- **Not in the template** — `env.template` (secret manifest), `aws/stack.yml` (CloudFormation; every instance carries `Environment=<staging|production>` and `App=<APP_NAME>`, the two tags the apply job targets on), `environments/<env>/env.config.json` (environment identity: app name, domain, ACME address, approval requirement, activation groups), and the applied bundle (`compose.yml`, `Caddyfile`, `env.keys.json`, `release.json`) are host-owned and live outside the template. The instance-side `env.config.json` is written by the host entry point unless the operator pre-writes it.

### Pack in CI, apply one release id (ADR-097, ADR-098)

The instance never renders, never computes a difference and never plans: it holds facts and two verbs.

- `newbie deploy-stack release --env <staging|production> --release <release.json> [--previous <bundle dir>]` renders `compose.yml`, `Caddyfile` and `env.keys.json` in CI, adds `release.json`, writes the four-member bundle under `deploy/out/<env>/<releaseId>/` and prints a preview. A release is identified by `releaseId = sha256(canonicalJson([{path, sha256}, …]))` over those members, so approval names an immutable document instead of a prediction.
- CI archives the bundle at `s3://<RELEASE_BUCKET>/releases/<releaseId>/` (with a sibling `source.json` for provenance) and asks a person to approve that id.
- `deploy.sh --observe` exports the actual state as JSON — per service the running image and container id, the applied migration sets, the secret's key set and digest, and the release this host runs — and changes nothing. It pulls no image.
- `deploy.sh --apply <releaseId>` fetches the four members from the bucket, verifies that they hash to the requested id, that `release.json` carries a schema version this instance reads and this environment, and that the release's approval is in hand, then lands the bundle, renders `.env` from the secret, pulls and converges. It records the result in `deployed.json` (per row: container, image, when it went live, which release; plus environment, release, `deployedAt`, `secretDigest`) and `events.jsonl` (`kind`: `apply`, `replay` or `rollback`).

`--apply` refuses three things, all about identity: a bundle that does not hash to the requested id, one assembled for another environment, and one whose approval is missing. "Required" is the stricter of the host's `env.config.json:approvalRequired` and the bundle's `release.json:approvalRequired`, so a bundle can tighten the policy but never relax it; `DEPLOY_APPROVED_BY` plus `DEPLOY_APPROVAL_REF` are the record of who approved what. A refusal writes no event, touches no artifact and changes no container — a refusal is not a release.

The instance's `env.config.json` is the environment identity (`region`, `secretId`, `appName`, `environment`, `approvalRequired`); the environment secret supplies the runtime keys and `RELEASE_BUCKET`. Recovering a host or rolling back is the same verb against another id: `--apply <releaseId>` re-fetches and re-converges exactly what that id names.

A virgin instance needs no manual seeding: the apply job sends `deploy/host/install-host.sh` as its SSM payload, and that script installs the release's scripts and the identity file before handing over to `--apply` (ADR-106). It takes no arguments — `appName` and `environment` come from the `App` / `Environment` tags, `secretId` is `<appName>/<environment>/env`, `region` comes from IMDS, and `approvalRequired` is `true`. A host that wants other values pre-writes `env.config.json`; the file is then never overwritten, and a file whose `environment` disagrees with the tag is refused.

### Private images (ADR-107)

A public repository's GHCR package inherits public visibility, so the host pulls anonymously with no configuration at all. For a private registry, put one key in the environment secret (`/<app>/<env>/env`):

- `DOCKER_AUTH_CONFIG` — a complete `~/.docker/config.json` body. One value covers every registry the release names, so a release that mixes a private GHCR image with public upstreams needs nothing else. Produce it with `docker login <registry>` on any machine, then `cat ~/.docker/config.json`; for GitHub the credential inside is a PAT with `read:packages` (classic) or `Packages: read` (fine-grained) — record its expiry in the host runbook.

There is no second spelling. The plain pair (`REGISTRY_USERNAME` / `REGISTRY_TOKEN`) this decision first carried was dropped on 2026-12-24: one pair has no registry identity, so a mixed release — which is the default stack — made the host try `docker login docker.io` with a GHCR credential and abort before a pull that would have worked. `DOCKER_AUTH_CONFIG` covers that case with docker's own format, and the pull remains the judge of whether an image is private.

Neither key belongs in `deploy/stack.yml`: an `env:` row renders into the containers' environment and would hand the credential to the application. ECR needs nothing here — the instance role's token is used per registry.

## Built-in monitoring (optional, env-gated)

`NewbieFactory` starts the built-in reporters automatically after the HTTP server is accepting traffic. Every reporter is a silent no-op unless its two variables are set, so no code wiring is required:

- module-hub self-registration: `MODULE_HUB_ENDPOINT` (complete report URL, posted verbatim) + `MODULE_HUB_TOKEN`
- dependency health snapshots: `HEALTH_ENDPOINT` + `HEALTH_TOKEN`
- backend request monitoring: `BACKEND_MONITOR_ENDPOINT` + `BACKEND_MONITOR_TOKEN`

Commented placeholders for all of them live in `.env.example`.

## Template revisions

`create` and `template update` scaffold from the repository tip by default, which is the `main` branch: the released skeleton. The skeleton evolves in the same repository as `@devbie/newbie`, so the tip skeleton always matches the current framework line; there is no separate template version sequence.

A drift gate in a consuming project must compare against that released skeleton, so `newbie template update --check` runs without a ref. Unreleased template commits live on `dev`; when you need to verify that a host can adopt them before release, run a one-off `--template-ref dev` check locally. Do not put that ref into a permanent workflow: an unreleased template commit would then decide whether the host repository is green.

To scaffold from a specific git branch or tag, pass `--template-ref` (any ref accepted by `git clone --branch`):

```bash
npx @devbie/newbie-cli create my-service --template-ref dev   # pre-release trial only
npx newbie template update --template-ref dev                # pre-release trial only
```

For a fully reproducible historical checkout, also pin the `@devbie/newbie` and `@devbie/newbie-cli` versions in `package.json` to the framework release contemporary with that ref.

## License

MIT
