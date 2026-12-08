# Running Kobo in containers

One image, three roles, one shared volume (`/work`: the repo checkout, its `.factory` state, and
`kobo.db`). Leases keep any number of workers off each other's tickets; planner jobs are claimed
atomically.

| Role | Count | Does |
|---|---|---|
| `api` | 1 | `kobo serve` on :8787: the console's upstream (`KOBO_UPSTREAM_URL`) |
| `coordinator` | exactly 1 | git pull, CI/issue sync, audit, a pool cycle, telemetry push |
| `worker` | N | pool cycles only |

```sh
cp deploy/kobo.env.example deploy/kobo.env   # fill in tokens; never commit it
docker compose -f deploy/compose.yml up -d --scale worker=4
```

The image is published as `ghcr.io/rararulab/kobo:latest` (and `:<sha>`) on every main push that
touches the binary or `deploy/`. Containers do not self-upgrade; pull a new image instead.

Limits: SQLite needs every role on one host (or one volume with working POSIX locks). Agent
logins come from env (`CLAUDE_CODE_OAUTH_TOKEN`, `OPENAI_API_KEY`); sandboxes use backend `none`
because the container is the isolation boundary.

## Kubernetes (local-rara)

Kobo's cluster is managed by Flux from **rararulab/kobo-gitops** (`clusters/local-rara`). It runs
namespace `kobo` with one RWO volume, `kobo-api` (with the cloudflared sidecar, http2),
`kobo-coordinator` (exactly one) and `kobo-worker` (scale freely), plus the database below. To
change any of that, edit the YAML in kobo-gitops; don't `kubectl apply` it here.
`deploy/k8s/install.sh` covers only what Flux does not manage: secrets from `~/.config/kobo/*`
and the CloudNativePG operator.

Releases: release-please keeps a release PR open on this repo. Merging it tags `vX.Y.Z`, and
`release.yml` reruns the gates, attaches binaries and publishes `ghcr.io/rararulab/kobo:X.Y.Z`. Flux
image automation commits that tag to kobo-gitops within about 5 minutes and rolls the
deployments. Main commits still publish `:<sha>` images (used by sandboxes and for testing), but
only release tags deploy. `kobo version` shows what is running.

Node prerequisites (local-rara): OrbStack with k8s enabled, `orb config set network_proxy none`
(LESSONS #18), and `app.start_at_login true`. Flux is pinned to v2.9.1 (v2.10 needs Kubernetes ≥1.35).

### Ventures (projects Kobo runs besides itself)

Each venture is its own repo under rararulab, new or existing:
`kobo project adopt rararulab/<name> [--create]`. Adopting a venture does four things:
- clones it to `<state>/projects/<name>`;
- registers it, and the coordinator pulls it every cycle;
- opens a paved-road PR with only the files it lacks: docs, holdout, CI, release-please,
  `release.yml` and a Dockerfile. A repo that has its own build keeps its build and sources;
- opens a kobo-gitops PR for `apps/<name>/`.

The kobo-gitops directory holds two namespaces from one image:
- `<name>-paper` follows every release tag;
- `<name>-live` is pinned and starts at 0 replicas, so going live is a human edit.

Secrets (`<name>-env`, for example exchange keys, and `ghcr`) are created by hand in each
namespace. Kobo never sees them.

The coordinator syncs CI and issues for each venture from its own repo (`repo_slug`, set by
`adopt`; older ventures learn it from their clone's `origin`). Kobo's own repo goes into `META`.
Incidents and issue tickets land on the venture, and comments and labels go back to its issues.

### Founder notifications

The coordinator (the `loop --ci-sync` role) sends a short message, in Chinese, with a console link,
when a human gate opens, when every implement agent becomes unavailable, when a project's main CI
goes red, when a ticket fails, and when a ticket stays in one stage for more than 6h. Each condition
is sent once, and again only if it clears and comes back. What was sent is kept in the database
(kv `notify`), so a restart doesn't re-send. The first run only records what is already true.
Delivery is best-effort: a failed POST is retried next cycle and never fails the loop.

| Variable | Meaning |
|---|---|
| `KOBO_NOTIFY_URL` | Unset = off. ntfy topic URL (`https://ntfy.sh/<topic>`) or any webhook taking a plain-text POST; for Telegram, `https://api.telegram.org/bot<token>/sendMessage` |
| `KOBO_NOTIFY_KIND` | `ntfy` (default: body = message, `Title` header) or `telegram` (Bot API JSON) |
| `KOBO_TELEGRAM_CHAT_ID` | Required when `KOBO_NOTIFY_KIND=telegram` |

### Database (Postgres via CloudNativePG)

kobo-gitops `apps/kobo/postgres.yaml`: CNPG `Cluster kobo-pg` (PG 17, one instance) and a nightly `pg_dump`
CronJob to `/work/backups`. Every Kobo pod gets `KOBO_DATABASE_URL` from CNPG's `kobo-pg-app`
secret; without it Kobo keeps using `<state_dir>/kobo.db` (SQLite).

Moving an existing SQLite ledger: scale Kobo to 0, then from a pod with the volume run
`kobo --state-dir /work/repo/.factory db copy-to "$KOBO_DATABASE_URL"` (refuses a non-empty
database). Store tests against a live Postgres: `zig build test -Dpg-test-url=postgres://...`.

### Sandbox (one pod per run)

With `KOBO_SANDBOX=k8s` (set on coordinator and workers) every agent, verify and holdout step runs
in its own short-lived pod (`engine/k8s_sandbox.zig`), attached with `kubectl run --rm -i` so
output and exit code flow back as before (about 2s overhead). The pod mounts only its ticket's
workspace (a subPath of `kobo-work`) and `agent-home` as `$HOME`. It cannot see other tickets,
the holdouts or the database, and gets no service-account token and no Kobo secrets. It runs
non-root with all capabilities dropped, RuntimeDefault seccomp, CPU/memory limits and a 1h
deadline. `KOBO_SANDBOX_RUNTIME_CLASS` adds gVisor/Kata on nodes that have it. OrbStack's
docker runtime does not, so local-rara uses runc. Agent CLI logins live in `agent-home`: log in
once with `kubectl -n kobo exec -it deploy/kobo-worker -- claude` (or `codex login`).

Holdout scripts (the repo holdout, the planner-written external holdouts and the Red-Green base
replay) run in sandbox pods too, passed inline as `sh -c`, never in the worker container that
holds `GH_TOKEN`, `KOBO_DATABASE_URL` and `FACTORY_API_TOKEN`.

**Per-profile agent homes.** By default every agent pod mounts the shared `agent-home`, which
holds every agent account's login. A pod for agent profile `<id>` mounts `agent-homes/<id>`
instead when that directory exists on the volume (the worker checks `/work/agent-homes/<id>`
before each run). It is a sibling of `agent-home`, not inside it, so pods still on the shared home
do not see it. No flag is needed: a profile without its own directory keeps the shared home.
The pod still mounts it at `/home/kobo`, so a profile's `account_dir` must exist at the same
path inside its own home. To move one profile over, copy only its own account:

```sh
kubectl -n kobo exec -it deploy/kobo-worker -- sh -c '
  id=claude-a; acct=.kobo/accounts/claude-a   # the profile id and its account_dir under /home/kobo
  mkdir -p /work/agent-homes/$id/$(dirname $acct)
  cp -a /home/kobo/$acct /work/agent-homes/$id/$acct
'
```

A profile with no `account_dir` uses the CLI's default login: log in fresh with
`HOME=/work/agent-homes/<id> claude` (or `codex login`). Once every profile has its
own directory, remove the logins from the shared `agent-home`: verify and holdout pods still
mount it, and should find only caches there.
