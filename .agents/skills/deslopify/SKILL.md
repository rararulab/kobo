---
name: deslopify
description: Run a read-only simplification survey of Kobo (Zig core/engine/runtime/interface, the web console and SDK, deploy, tests) to find accumulated AI-slop debt, or implement findings a maintainer selected from a previous round.
---

<!-- Adapted for Kobo from fast/logforth .agents/skills/deslopify/SKILL.md
     (Apache-2.0, upstream commit ef31795918ca252e2326b67db3b6c17634f893ca). -->

# Deslopify

## Survey

Default to a read-only survey for simplification requests (including "look for another round"). Do not modify the working tree or create report files. Inspect the latest `origin/main`, fetching it if possible, or the target the caller names. When the target differs from the current checkout, read its tree through git without switching branches. Record the exact short SHA you inspected. Check recent merges, open PRs, and any review decisions the user supplied before you revive a proposal. If the evidence points beyond the last round's files, follow it.

Step back from the incremental, agent-written commit history and read the codebase as a whole against `SPEC.md`, `INVARIANTS.md`, `AGENTS.md`, `docs/ZIG_STANDARDS.md` and `docs/subsystems/`. Many small agent PRs tend to leave the same debris:
- patchwork states and defensive glue;
- one-caller helpers and flags nobody sets;
- stubs that never shipped;
- comments that narrate history instead of stating contracts;
- the same rule implemented twice in different layers.

Aim for a cleaner mental model and less accidental complexity. What "simpler" means depends on the file's role:
- `src/core` and `src/engine` are pure and Sans-I/O. They favor small types, explicit invariants and assertions that guard real preconditions.
- `src/runtime` is the imperative shell. It favors thin I/O around engine decisions, with no business rules.
- `src/interface` covers the CLI, HTTP and MCP. It favors declarative tables and favors clap specs (`cli/args.zig`) over branching.
- Tests, `holdout/` and `tools/` favor self-evident oracles and direct setup a reader can trust at a glance.

Both targeted cleanups and deeper boundary redesigns are in scope when they remove real friction or reveal a stronger invariant. Unify code around shared contracts rather than surface likeness. Trace each candidate through its real callers and tests, and skip purely cosmetic churn.

Useful starting lenses (not an exhaustive checklist):

- **Layering:** decisions made in `runtime/` that belong in `engine/` as pure functions; I/O or clock reads creeping toward `engine/`; interface handlers doing store work that a `Store` method or engine command should own (`engine/commands.zig` is the single mutation path).
- **Persistence:** SQL scattered outside `store*.zig`; one query written per call site; `Db.pick` dialect splits that one portable statement could replace; serialized structs carrying fields nothing reads.
- **Dead options and backends:** sandbox backends, CLI flags, `StepHooks` fields, env knobs or gateway profile fields that no deployment sets; probes and fallbacks for situations that cannot occur in production (Kubernetes + Postgres, or macOS dev).
- **Error handling:** `catch {}` / `catch null` that hides an operational failure, or errors re-wrapped without context. Also check the opposite: assertions that guard nothing a caller could violate, kept to satisfy assertion density instead of an invariant.
- **Web console/SDK:** logic in components that belongs in `@kobo/sdk` selectors (pure and tested); duplicate formatting; props and state nobody reads; polling that the event stream (`/api/v1/stream`) now makes redundant.
- **Tests:** fixtures larger than the behavior under test; tests that mirror literals or control flow instead of guarding an observable regression; missing tests at real seams (store merge, leases, CI watch, sandbox rendering).

Open the report in the conversation with the inspected short SHA, scope, and any round-specific focus or constraints. Rank the findings worth doing, and separate straightforward internal simplifications from broader design or API proposals. For each finding, give:
- the current code and its call sites;
- why the change helps, given that code's role;
- the proposed simplification or redesign;
- any API, wire-format (HTTP/SDK/ledger JSON) or behavior impact;
- the test or behavior that tells a correct change from a wrong one.

Cite exact file paths, line ranges, symbols, and the relevant PRs or commits. List suspected correctness bugs separately, and label which ones you verified. An empty or short list is a valid result. End the survey once you have reported it.

## Implement selected findings

When the maintainer selects items, carry them and their review constraints forward. By default, put each item in one coherent, reviewable commit, all in one PR, and keep trial-and-error out of the history. Respect the layer boundaries and the 600-line file / 75-line function limits. Never relax assertions in `holdout/verify.sh` or `tools/check_zig_style.sh` to make a check pass. Before handing over, run all of the gates:
- `zig fmt build.zig src/ && zig build check`
- `zig build && ./holdout/verify.sh`
- in `web/`: `bun run typecheck && bun run lint && bun run test`

Confirm each bug fix with a focused regression test at the seam where it broke. If a finding generalizes into a rule, record it in `LESSONS.md`. Return the PR, the commit list, and the validation results for review.
