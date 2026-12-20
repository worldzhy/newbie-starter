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
- **Not in the template** — `env.template` (secret manifest), `aws/stack.yml` (CloudFormation), `environments/<env>/env.config.json` (environment identity: app name, domain, ACME address, approval requirement, activation groups), and the instance-side `env.config.json` + rendered artifacts (`compose.yml`, `Caddyfile`, `env.keys.json`) are host-owned and live outside the template.

### Render in CI, execute one approved plan (ADR-096 D5/D11, ADR-097)

> **Superseded contract (devbie ADR-098, adopted 2026-12-21).** A release is no longer identified by a plan: it is a `releaseId` over an immutable bundle, and the instance exposes `--observe` / `--apply <releaseId>`. Everything below that mentions `plans/`, `planId` and `.sha` describes the shipped 1.x implementation until this template migrates; do not build new hosts on that surface.

The instance never renders and never computes a difference; it holds three facts and two verbs:

- `newbie deploy-stack render --env <staging|production> --release <release.json>` renders the artifacts in CI from `stack.yml`, the environment identity and the release's pinned image digests: `compose.yml`, `Caddyfile`, `env.keys.json`. They ship with the release package.
- `newbie deploy-stack plan --env <env> --release <release.json> --observed <observed.json>` compares the declaration with what the instance reported and writes `plans/<planId>.json`, where `planId` is the sha256 of the plan's canonical body without its own id.
- `deploy.sh --observe` exports that actual state as JSON (running image per row, container config hashes, the hashes the shipped artifacts resolve to, pending migrations, the secret's key set) and changes nothing.
- `deploy.sh --apply <planId>` executes exactly that plan and records the result in `deployed.json` (per row: digest, when it went live, which plan) and `events.jsonl`.

`--apply` refuses four things before it touches a container: an expired plan, a plan the event log already records, a plan whose artifacts hash differently or whose stack facts no longer hold, and a plan that requires an approval the caller did not bring. Approval is an external signal, not a command: the plan carries `approvalRequired` (computed where the environment identity and the migrations were known), and `--apply` requires `DEPLOY_APPROVED_BY` plus `DEPLOY_APPROVAL_REF` when it is true. A refusal writes no event — a refusal is not a release.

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
