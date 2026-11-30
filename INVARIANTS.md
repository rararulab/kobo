# Meta-Factory Mechanical Invariants (`INVARIANTS.md`)

Every PR, self-bootstrap pass, and release candidate for `factory` MUST satisfy these invariants. They are verified automatically by `zig build test` and `holdout/verify.sh`.

1. **Zero External Build Dependencies**: `factory` compiles cleanly with standard Zig `0.16.0` (`zig build` and `zig build test`) with no system C libraries required.
2. **Deterministic State Transitions**: No ticket may jump directly from `implementing` to `releasing` or `live`; it must pass `verifying`, `reviewing`, and `holdout`.
3. **Circuit Breaker Guarantee**: Reaching `max_verify_retries` on verification failure MUST transition the ticket to `researching` rather than looping indefinitely in `implementing`.
4. **Budget Cap Enforcement**: Exceeding ticket or project `budget_cents` MUST halt execution and open a `billing_budget` Human Gate without blocking other ready tickets.
5. **Alert Deduplication**: Submitting identical alerts `(project_id, fingerprint, release_sha)` MUST NOT create duplicate open Incident tickets.
6. **P0 Rollback First**: A `p0` production alert against an active release with a known `previous_good_sha` MUST record a `rolled_back` release receipt and restore `active_sha` BEFORE SRE investigation begins.
7. **External Holdout Isolation**: `holdout/verify.sh` acts as a black-box verifier executing the compiled `zig-out/bin/factory` binary over CLI, HTTP, and MCP protocols.
8. **Observability by Construction**: The HTTP control plane MUST expose `/healthz` (200 OK) and `/metrics` (Prometheus text format).
