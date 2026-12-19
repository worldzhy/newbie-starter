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

`deploy/` ships a reference single-host production stack (Docker Compose behind Caddy, S3 backups, CloudWatch metrics). Files fall into three ownership classes:

- **Framework-synced** — `scripts/*.sh`, `compose.framework.yml`, `Caddyfile.tmpl`: owned by this template and kept byte-identical in consuming projects via `newbie template update`; never edit them downstream.
- **Host-owned compose layers** — `compose.datastores.yml` defines every stateful service (ADR-093; scaffolded once, never overwritten) and `compose.application.yml` is the host-private overlay tooling never touches. Scripts always run docker compose with `compose.framework.yml`, `compose.datastores.yml` and `compose.application.yml` in that order.
- **Scaffold defaults** — `clickhouse/config.d/memory.xml`: copied by `create` but never synced; tune per host.
- **Not in the template** — `env.template` (secret manifest), `aws/stack.yml` (CloudFormation), and the two host config JSONs (`deploy.config.json` / `env.config.json`; schema in `scripts/lib.sh`) are host-owned and live outside the template.

### Release plan and approval (ADR-094)

`deploy/scripts/deploy.sh` has three actions:

- `deploy.sh` — converge the whole stack to `deploy.config.json` (unchanged default).
- `deploy.sh --plan` — render `.env` from the secret and compute the release plan; nothing is converged. Writes `release-notes/<planId>.json` and prints the `planId`.
- `deploy.sh --apply <planId>` — execute exactly that plan once, after validating that the file still hashes to its id, has not expired, was never executed, and still matches the host state.

A plan is canonical JSON addressed by `planId = sha256(canonical plan JSON)` and carries four fact groups — image references, service actions, pending migrations and the secret-key × service mapping — but no commit list. Every fact is read from the instance (compose model, containers, databases, image payloads, Secrets Manager); any failed read aborts instead of producing an empty plan. The compose model is resolved after `.env` is re-rendered from the secret, and service hashes are taken on a model with the resolved `environment` inlined (`env_file: !reset []`), so a service action reflects an env change as well as a compose edit (ADR-094 amendment C). Plans expire after 1 hour by default (`DEPLOY_PLAN_TTL_SECONDS`).

Approval is an external signal, not a command: `approvalRequired` in the host's `env.config.json` defaults to `true` (fail closed), so a host that needs no approval must declare `false` explicitly (staging does; prod keeps `true`). `--apply` then requires `DEPLOY_APPROVED_BY` plus `DEPLOY_APPROVAL_REF`. The event log (`deploy-events.jsonl`) records `planId` and, when present, `approval: {by, at, ref}`; `deploy.sh` remains its only writer.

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
