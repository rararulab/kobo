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

`deploy/k8s/kobo.yaml`: namespace `kobo`, one RWO volume, `kobo-api` (with the cloudflared
sidecar, http2), `kobo-coordinator` (exactly one), `kobo-worker` (scale freely). Install or
update on the node with `deploy/k8s/install.sh` (secrets come from `~/.config/kobo/*`).

CD: the image workflow publishes multi-arch `ghcr.io/rararulab/kobo:<sha>`. Each coordinator cycle
runs `kobo-rollout`, which moves all three deployments to the newest main image whose `verify` CI
job passed. RBAC only allows patching those three deployments.

Node prerequisites (local-rara): OrbStack with k8s enabled, `orb config set network_proxy none`
(LESSONS #18), and `app.start_at_login true`. The pre-k8s launchd jobs are parked in
`~/Library/LaunchAgents/disabled-pre-k8s/`; to roll back, scale the deployments to 0, move the
plists back, and `launchctl bootstrap` them (state: `.factory/backups/kobo.pre-k8s-*.db`).

### Database (Postgres via CloudNativePG)

`deploy/k8s/postgres.yaml`: CNPG `Cluster kobo-pg` (PG 17, one instance) and a nightly `pg_dump`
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
