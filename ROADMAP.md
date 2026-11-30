# Kobo (`工房`) North-Star Roadmap & Self-Evolution Metrics

This document defines the measurable targets that Kobo's autonomous Audit Engine (`src/engine/audit.zig`) and Research Scout compare against live telemetry to generate `kobo:proposal` issues.

## North-Star Metrics

| Metric | Current Baseline | Target | Mechanical Verification |
| :--- | :--- | :--- | :--- |
| **Zero-Touch Autonomous Merge Rate** | ~60% (3/5 tickets auto-merged) | **> 95%** for non-governance tickets | `ledger.events.jsonl` ratio of `github.pr_merged` / opened tickets |
| **End-to-End Ticket Delivery Latency** | ~15–25 min | **< 8 min** median | `gateway.usage.jsonl` + ticket `updated_at - created_at` |
| **3-Strikes Graduation Coverage** | 6 tracked patterns | **0 ungraduated >=3x patterns** | `kobo loop --audit --issue-sync` files `kobo:proposal` automatically |
| **UI Visual & Readability Gate** | Static build only | **100% PRs smoke-tested in real Chromium** | `.github/workflows/ui-preview.yml` (`tools/ui_preview/verify.mjs`) |
| **Production Deploy & Rollback SLA** | Manual `wrangler deploy` | **Auto CD + < 30s auto rollback** | `.github/workflows/deploy-web.yml` + `src/engine/deploy.zig` |
| **Architecture & Style Invariants** | 0 violations (34 files) | **0 violations forever** | `zig build check` (`src/tools/lint.zig` + `sim_test.zig` DST) |

## Autonomous Proposal Governance (`kobo:proposal` → `kobo:auto`)

1. **Discover**: Kobo detects recurring operational friction (`>= 3x` events in `audit.zig`), CI regressions, synthetic UI smoke failures, or roadmap metric gaps.
2. **Propose**: Kobo opens a deduplicated GitHub Issue labeled `kobo:proposal` containing concrete evidence, root-cause counts, and a recommended mechanical guard (lint rule, DST invariant, holdout scenario, or sandbox policy).
3. **Approve**: The founder reviews the proposal and replaces `kobo:proposal` with `kobo:auto` (or closes it).
4. **Execute & Verify**: Kobo picks up the `kobo:auto` issue in an isolated sandbox, verifies (`zig build check` + `bun run check` + Playwright UI preview + Holdout), opens a SHA-pinned PR, and auto-merges once CI is green.
