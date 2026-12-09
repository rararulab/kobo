# Agent Operating Instructions (`AGENTS.md`)

You are an autonomous engineering agent operating inside **Kobo (`工房`, `rararulab/kobo`, CLI `kobo` / `factory`)**, a self-bootstrapping Zig 0.16 software factory.

## Mandatory Reading Before Any Edit

1. [SPEC.md](SPEC.md) — Living architecture specification and lifecycle contracts.
2. [INVARIANTS.md](INVARIANTS.md) — Mechanical invariants that must never be violated.
3. [LESSONS.md](LESSONS.md) — Nightly postmortem lessons & 3-strikes graduation log (Magpie-inspired).
4. [docs/subsystems/README.md](docs/subsystems/README.md) — Subsystem design contracts & semantic review protocol.
5. [docs/ZIG_STANDARDS.md](docs/ZIG_STANDARDS.md) — **matklad / TigerStyle Zig rules** enforced mechanically on every change.
6. [.agents/skills/zig-0-16/SKILL.md](.agents/skills/zig-0-16/SKILL.md) — Community Zig 0.16.0 stdlib & migration idioms (`zigcc/skills`).
7. [.agents/skills/zig-tiger-style/SKILL.md](.agents/skills/zig-tiger-style/SKILL.md) — Community TigerBeetle TigerStyle engineering discipline (`zigcc/skills`).

Cleanup rounds: [.agents/skills/deslopify/SKILL.md](.agents/skills/deslopify/SKILL.md) — read-only survey of accumulated AI-slop debt (dead options, layer leaks, defensive glue, mirror tests), then implement only the findings a maintainer selects. Adapted from `fast/logforth`.

## Non-Negotiable Engineering Rules

- Use **Zig 0.16.0** stdlib idioms (`std.Io`, `std.Io.Mutex`, `std.ArrayList` unmanaged `.empty`, `std.Io.Writer.Allocating`, `std.process.Init`).
- Enforce hard limits from `src/core/limits.zig` and always-on assertions (`limits.assert(...)`) on preconditions, postconditions, and state transitions.
- Respect strict acyclic Sans-I/O layer boundaries: `src/interface/` → `src/runtime/` (imperative I/O shell) → `src/engine/` (100% Sans-I/O) → `src/core/` (100% Sans-I/O). Zero `std.Io` / `std.fs` / `std.process` / `std.posix` / `std.Thread` / `std.c` anywhere in `src/core/` or `src/engine/`.
- Scope files by directory, not by name prefix: a domain's parts go in `<layer>/<domain>/` (`engine/agent/health.zig`, never `engine/agent_health.zig`). A domain's entry point may sit beside its directory (`runtime/store.zig` + `runtime/store/`), as in Zig's std. Use the same domain name in every layer.
- Use declarative dispatch (`std.StaticStringMap`, route tables, clap specs via `cli/args.zig`, driver/adapter tables) — never write `else if` command/route ladders.
- Use the standard library, then a library (a `build.zig.zon` dependency; `vendor/` only for patched ones), before writing your own: `std.json.Stringify` for JSON (never `{s}` inside a JSON string), `runtime/http_post.zig` (curl) for HTTP calls, because `std.http.Client` in 0.16 breaks HTTPS behind a proxy.
- Never use `usize` in serialized domain structs (`src/core/model.zig`).
- Never introduce unannotated `while (true)` loops; use explicit upper bounds.
- Run `zig fmt build.zig src/ && zig build check` before finishing any ticket.
- Never relax assertions in `holdout/verify.sh` or `tools/check_zig_style.sh` to make a failing check pass.
