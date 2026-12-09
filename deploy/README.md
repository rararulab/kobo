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
logins come from env (`CLAUDE_CODE_OAUTH_TOKEN`, `CODEX_API_KEY`, `GEMINI_API_KEY`); sandboxes use backend `none`
because the container is the isolation boundary.

## Kubernetes (rara-linux)

Kobo runs on rara-linux, a k3s node (`KOBO_NODE_NAME=rara-linux`). Two GitOps repos manage it:
- **rararulab/gitops** `apps/kobo`: namespace `kobo`, its limits and network policy, the secrets
  (SOPS), image automation and the Flux sync below. Changes there go through a PR.
- **rararulab/kobo-gitops** `clusters/rara-linux`: the workloads. Flux applies it as
  `kobo-deployer`, which may change namespace `kobo` only. It runs one RWO volume, `kobo-api`
  (with the cloudflared sidecar, http2), `kobo-coordinator` (exactly one) and `kobo-worker`
  (scale freely), plus the database below. To change any of that, edit the YAML in kobo-gitops;
  don't `kubectl apply` it here.

`clusters/rara-linux` reuses `clusters/local-rara/apps/kobo` through a kustomize overlay.
local-rara (OrbStack, Apple Silicon) ran Kobo until 2026-12-09 and is kept at 0 replicas with its
Flux suspended, as the rollback: exactly one coordinator may run, so never start both.
`deploy/k8s/install.sh` is for a standalone cluster like that one: it creates the secrets from
`~/.config/kobo/*` and installs the CloudNativePG operator.

Releases: release-please keeps a release PR open on this repo. Merging it tags `vX.Y.Z`, and
`release.yml` reruns the gates, attaches binaries and publishes `ghcr.io/rararulab/kobo:X.Y.Z`. Flux
image automation commits that tag to kobo-gitops within about 5 minutes and rolls the
deployments. Main commits still publish `:<sha>` images (used by sandboxes and for testing), but
only release tags deploy. `kobo version` shows what is running.

Standalone node prerequisites (local-rara): OrbStack with k8s enabled, `orb config set network_proxy none`
(LESSONS #18), and `app.start_at_login true`. Flux is pinned to v2.9.1 (v2.10 needs Kubernetes ≥1.35).

### Ventures (projects Kobo runs besides itself)

Each venture is its own repo under rararulab, new or existing:
`kobo project adopt rararulab/<name> [--create]`. Adopting a venture does five things:
- clones it to `<state>/projects/<name>`;
- registers it, and the coordinator pulls it every cycle;
- opens a paved-road PR with only the files it lacks: docs, holdout, CI, release-please,
  `release.yml` and a Dockerfile. A repo that has its own build keeps its build and sources;
- opens a kobo-gitops PR for `clusters/<node>/apps/<name>/` (`<node>` is `KOBO_NODE_NAME`, set
  in `kobo-env`; `rara-linux` today) with the deployments. Kobo's own sync (`clusters/<node>/`)
  never lists it;
- opens a rararulab/gitops PR for `apps/<name>/`, with what `kobo-deployer` may not create: the
  two namespaces, an admin RoleBinding for `kobo-deployer` in each, the image policy, and the
  venture's own Flux Kustomization, which applies `clusters/<node>/apps/<name>/` as `kobo-deployer`.

The rararulab/gitops PR needs a human merge. The two PRs may be merged in either order: until both
are in, only the venture's Flux Kustomization fails, never Kobo's own. Two namespaces from
one image:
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
goes red, when a ticket fails, when a ticket stays in one stage for more than 6h, and when an agent
reports a problem with its task or environment (a `KOBO_PROBLEM:` line in its reply, such as a
credential that is rejected; the same problem is sent once a week at most). Each condition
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
in its own short-lived pod (`engine/sandbox/k8s.zig`), attached with `kubectl run --rm -i` so
output and exit code flow back as before (about 2s overhead). The pod mounts only its ticket's
workspace (a subPath of `kobo-work`) and `agent-home` as `$HOME`. It cannot see other tickets,
the holdouts or the database, and gets no service-account token and no Kobo secrets. It runs
non-root with all capabilities dropped, RuntimeDefault seccomp and a 1h deadline. It requests
250m CPU and 512Mi (what the scheduler reserves) and is limited to 2 CPU and 4Gi. `KOBO_SANDBOX_RUNTIME_CLASS` adds gVisor/Kata on nodes that have it. OrbStack's
docker runtime does not, so local-rara used runc. To give the agents credentials, see
[在 k8s 上接入智能体](#在-k8s-上接入智能体).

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

### 在 k8s 上接入智能体

**Sign in from the console (start here).** 智能体 → 「接入」 → 「用 Claude / ChatGPT 账号登录」. The
API pod runs the CLI's own login (`claude auth login`, `codex login --device-auth`) with an empty
home and none of Kobo's environment, and the dialog relays its link and code: ChatGPT takes the
code on its page, Claude's page shows one to paste back. When the CLI is done, the login file moves
to `agent-homes/<id>` and any key saved from the console is cleared, since a key would win over it.
Kobo never reads the file. One sign-in runs at a time, for at most 15 minutes; a failed or cancelled
one leaves the old login in place. Route: `POST /api/v1/agents/login` (`start`, `status`, `submit`,
`cancel`). Gemini takes a key.

The rest of this section is what lies underneath. Agent pods get credentials one of two ways. Neither needs a code change per account, and the
worker never sees them. Profile ids come from `kobo gateway status --json` (kv `gateway`):
`claude-impl`, `codex-impl`, `gemini-impl`, `gemini-plan`, `agy-impl`, `agy-plan`.

| Kind | Token path: key in the secret | Login-dir path: run in the login pod |
|---|---|---|
| claude | `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token`) or `ANTHROPIC_API_KEY` | `claude`, then `/login` |
| codex | `CODEX_API_KEY` (`codex exec` ignores a bare `OPENAI_API_KEY`) | `codex login --device-auth` |
| gemini | `GEMINI_API_KEY` | `gemini`, then "Login with Google" |
| agy | none: login only | not possible: agy is a native binary, not on npm, so it is not in the image |

**Token path (API keys, long-lived OAuth tokens).** Every agent pod gets two optional secrets as
`envFrom`: the shared `kobo-agent-env`, then its own `kobo-agent-<profile id>`. The profile's own
secret wins on a duplicate key. Its name is the id lowercased, with any character other than
`[a-z0-9]` turned into `-`. Verify and holdout pods get neither. A missing secret is skipped, and
a new or changed secret applies from the next run:

```sh
kubectl -n kobo create secret generic kobo-agent-claude-impl --from-literal=CLAUDE_CODE_OAUTH_TOKEN='<token>'
kubectl -n kobo create secret generic kobo-agent-codex-impl  --from-literal=CODEX_API_KEY='<key>'
kubectl -n kobo create secret generic kobo-agent-gemini-impl --from-literal=GEMINI_API_KEY='<key>'
# one key for every profile instead:
kubectl -n kobo create secret generic kobo-agent-env --from-literal=GEMINI_API_KEY='<key>'
```

**From the console (no kubectl).** The 智能体 page has one row per provider.
「改用密钥」 takes one pasted value: an API key, or for Claude also the token from `claude setup-token`
(told apart by its prefix). It is saved for every profile of that provider, and a key of the other
sort saved earlier is cleared. 保存 sends it to
`POST /api/v1/agents/credentials` (`{profile_id, key, value}`, or `action: "clear"`). The API pod
writes it to `kobo-agent-<id>` with `kubectl apply --server-side`, the secret on stdin, under a
field manager of its own per key (`kobo-api/<KEY>`). So a clear removes only that key, keys written
with plain kubectl stay, and the API needs `patch` (plus `create` for a new secret) but never
`get`. Only allowlisted keys of the profile's kind are accepted (the table above), as one line of
printable ASCII up to 2048 bytes. The value is never logged, returned, stored in the database or
put in an event; the event `agent.credential_set` holds only the profile id and key name. The key
name is recorded in kv `agent_credentials:<id>`, which status counts as present while the secret is
unreadable, and a save clears the profile's cooldown so its next run tries it. The row toggle
(`POST /api/v1/agents/enabled`) turns a profile on or off for routing. Outside a cluster the API
answers `NotInCluster`. The Role (kobo-gitops) lists the secret names it may patch: a new profile
needs its `kobo-agent-<id>` added there.

**Login-dir path (subscription logins, several accounts of one kind).** This opens an interactive
pod on the sandbox image with `agent-homes/<id>` as `$HOME`, creating the directory first. Run
the CLI's own login there, then `exit`. The login stays on the volume. From then on that
profile's sandbox pods mount this home instead of the shared `agent-home`, so a login kept only
in the shared home no longer applies to it.

```sh
kubectl -n kobo exec -it deploy/kobo-worker -- kobo --state-dir /work/repo/.factory agent login <profile id>
```

Several accounts of one kind: add a profile per account (for example `claude-b`), add it to a
routing group, then log each one in.

**Status.** `kobo agent status` shows, for each profile, whether the CLI is in the image, where its
credentials come from (secret, home or none) and its current unavailable reason. The coordinator
saves this once a cycle, and the console's 智能体 page shows it as 未接入 / 已接入 / 冷却中, with a
one-line hint. Kobo's ServiceAccount may create pods that reference these secrets, but it cannot
read them. So a profile without a home login, or a key saved from the console, shows 未知.

```sh
kubectl -n kobo exec deploy/kobo-coordinator -- kobo --state-dir /work/repo/.factory agent status
```
