import { describe, expect, test } from "bun:test";
import { KoboClient } from "./client";
import {
  createEmptyTelemetry,
  filterTickets,
  formatDurationMs,
  formatUsd,
  getEventMessage,
  groupTicketsByStage,
  inferRunStage,
  isProfileCoolingDown,
  isShaPinned,
  parseReceiptRun,
  parseTelemetrySnapshot,
  resolveTelemetryRuns,
  selectAgentAlerts,
  selectTicketEvents,
  selectTicketRuns,
  shortSha,
  stripAnsi,
} from "./selectors";
import type { Ticket } from "./types";

const sampleTickets: Ticket[] = [
  {
    id: "META-T1",
    project_id: "META",
    title: "[p0] ci:Kobo CI failure",
    brief: "Fix flaky timing",
    kind: "incident",
    stage: "reviewing",
    priority: 0,
    budget_cents: 500,
    spent_cents: 20,
    verify_retries: 0,
    research_rounds: 0,
    candidate_sha: "7a2f2461999000",
    verified_sha: "7a2f2461999000",
    reviewed_sha: "7a2f2461999000",
    holdout_sha: "",
  },
  {
    id: "V1-T1",
    project_id: "V1",
    title: "Add billing webhook",
    brief: "Stripe webhook",
    kind: "feature",
    stage: "live",
    priority: 2,
    budget_cents: 300,
    spent_cents: 40,
    verify_retries: 0,
    research_rounds: 0,
    candidate_sha: "abc123456789",
    verified_sha: "stale000",
    reviewed_sha: "",
    holdout_sha: "",
  },
];

describe("@kobo/sdk pure selectors", () => {
  test("shortSha truncates long SHAs and handles empty values", () => {
    expect(shortSha("7a2f2461999000")).toBe("7a2f246");
    expect(shortSha("")).toBe("—");
  });

  test("isShaPinned requires candidate, verified, and reviewed SHAs to match", () => {
    expect(isShaPinned(sampleTickets[0] as Ticket)).toBe(true);
    expect(isShaPinned(sampleTickets[1] as Ticket)).toBe(false);
  });

  test("filterTickets and groupTicketsByStage maintain canonical stage order", () => {
    const metaOnly = filterTickets(sampleTickets, "META", "kobo");
    expect(metaOnly).toHaveLength(1);
    expect(metaOnly[0]?.id).toBe("META-T1");

    const grouped = groupTicketsByStage(sampleTickets);
    expect(grouped.map((g) => g.stage)).toEqual(["reviewing", "live"]);
  });

  test("isProfileCoolingDown compares unix seconds deterministically", () => {
    expect(isProfileCoolingDown({ cooldown_until: 2000 }, 1500)).toBe(true);
    expect(isProfileCoolingDown({ cooldown_until: 1000 }, 1500)).toBe(false);
  });

  test("parseReceiptRun parses structured Zig run JSON and strips ANSI codes", () => {
    const raw = JSON.stringify({
      run_id: "verify-META-T2-99",
      command: "zig build check",
      exit_code: 0,
      duration_ms: 4120,
      stdout: "\u001b[32mPASSED\u001b[0m",
      stderr: "",
    });
    const parsed = parseReceiptRun({
      name: "verify-META-T2-99.json",
      size_bytes: raw.length,
      tail: raw,
    });
    expect(parsed.ticket_id).toBe("META-T2");
    expect(parsed.exit_code).toBe(0);
    expect(parsed.stdout).toBe("PASSED");
    expect(stripAnsi("\u001b[31mERR\u001b[0m")).toBe("ERR");
    expect(getEventMessage({ message: "hello from zig" })).toBe("hello from zig");
  });
});

describe("@kobo/sdk KoboClient", () => {
  test("ticketAction posts the typed action and surfaces the server's error name", async () => {
    const seen: unknown[] = [];
    const client = new KoboClient({
      fetchImpl: async (url, init) => {
        expect(String(url)).toBe("/api/v1/tickets/actions");
        const body = JSON.parse(String(init?.body));
        seen.push(body);
        if (body.action === "resume") {
          return new Response(JSON.stringify({ error: "InvalidTransition" }), { status: 409 });
        }
        return new Response(JSON.stringify({ ok: true, op: "set_priority", id: body.ticket_id }));
      },
    });
    const ok = await client.ticketAction({
      ticket_id: "META-T1",
      action: "set_priority",
      priority: 0,
    });
    expect(ok.id).toBe("META-T1");
    expect(seen[0]).toEqual({ ticket_id: "META-T1", action: "set_priority", priority: 0 });
    await expect(client.ticketAction({ ticket_id: "META-T1", action: "resume" })).rejects.toThrow(
      "InvalidTransition",
    );
  });

  test("fetches telemetry snapshot using injected fetch implementation", async () => {
    const mockSnap = createEmptyTelemetry("local-rara", 1_700_000_000);
    const client = new KoboClient({
      baseUrl: "https://kobo.example.workers.dev",
      fetchImpl: async (url) => {
        expect(String(url)).toBe(
          "https://kobo.example.workers.dev/api/v1/telemetry?node=local-rara",
        );
        return new Response(JSON.stringify(mockSnap), { status: 200 });
      },
    });
    const out = await client.fetchTelemetry("local-rara");
    expect(out.node.name).toBe("local-rara");
  });

  test("fetchTelemetry normalizes legacy receipts-only responses into structured runs", async () => {
    const legacyPayload = {
      node: { name: "edge-node", timestamp: 1_700_000_123 },
      events: [
        {
          seq: 1,
          timestamp: 1_700_000_100,
          kind: "blueprint.verified",
          actor: "verifier",
          project_id: "META",
          entity_id: "META-T4",
          message: ".factory/runs/verify-META-T4-1.json",
        },
      ],
      receipts: [
        {
          name: "verify-META-T4-1.json",
          size_bytes: 96,
          tail: JSON.stringify({
            run_id: "verify-META-T4-1",
            command: "zig build check",
            exit_code: 0,
            duration_ms: 912,
            stdout: "ok",
            stderr: "",
          }),
        },
      ],
    };
    const client = new KoboClient({
      baseUrl: "https://kobo.example.workers.dev",
      fetchImpl: async () => new Response(JSON.stringify(legacyPayload), { status: 200 }),
    });
    const out = await client.fetchTelemetry("edge-node");
    expect(out.events[0]?.message).toBe(".factory/runs/verify-META-T4-1.json");
    expect(out.runs).toHaveLength(1);
    expect(out.runs[0]?.run_id).toBe("verify-META-T4-1");
    expect(out.runs[0]?.duration_ms).toBe(912);
  });
});

describe("@kobo/sdk Zig-to-TypeScript telemetry contract & ANSI helpers", () => {
  test("stripAnsi removes CSI colors, cursor sequences, and OSC links cleanly", () => {
    const raw =
      "\u001b[1;32m[PASS]\u001b[0m all 36 tests passed\n" +
      "\u001b[31merror:\u001b[0m \u001b]8;;https://example.com\u0007details\u001b]8;;\u0007\n" +
      "\u001b[2Kplain line";
    expect(stripAnsi(raw)).toBe("[PASS] all 36 tests passed\nerror: details\nplain line");
    expect(stripAnsi("no escapes here")).toBe("no escapes here");
  });

  test("inferRunStage and formatDurationMs produce readable run metadata", () => {
    expect(inferRunStage("impl-META-T4-12-try1-agy-impl")).toBe("implementing");
    expect(inferRunStage("verify-META-T4-13")).toBe("verifying");
    expect(inferRunStage("review-META-T4-14")).toBe("reviewing");
    expect(inferRunStage("holdout-META-T4-15-ext-1")).toBe("holdout");
    expect(inferRunStage("release-META-T4-16")).toBe("releasing");
    expect(inferRunStage("research-META-T4-17")).toBe("researching");
    expect(inferRunStage("unknown-file")).toBe("run");

    expect(formatDurationMs(420)).toBe("420ms");
    expect(formatDurationMs(1450)).toBe("1.5s");
    expect(formatDurationMs(125_000)).toBe("2m 5s");
  });

  test("parses realistic Zig-emitted telemetry JSON with LedgerEvent.message and structured runs[]", () => {
    const zigEmittedJson = JSON.stringify({
      node: { name: "local-rara", state_dir: ".factory", timestamp: 1732960000 },
      ledger: {
        version: 1,
        projects: [
          {
            id: "META",
            name: "Kobo",
            repo_path: ".",
            cloud_target: "multi-cloud-gitops",
            budget_cents: 5000,
            spent_cents: 120,
            active_sha: "abc1234567890",
            previous_good_sha: "def0987654321",
            verify_cmd: "zig build check",
            holdout_cmd: "./holdout/verify.sh",
          },
        ],
        tickets: [sampleTickets[0]],
        gates: [],
        incidents: [],
        research: [],
        knowledge: [],
        releases: [],
      },
      gateway: { version: 1, profiles: [], groups: [] },
      self_upgrade: {
        consecutive_failures: 0,
        frozen: false,
        upgrades_succeeded: 2,
        upgrades_rolled_back: 0,
        last_good_sha: "abc1234567890",
      },
      events: [
        {
          seq: 11,
          timestamp: 1732959900,
          kind: "ticket_created",
          actor: "orchestrator",
          project_id: "META",
          entity_id: "META-T1",
          message: "Created ticket META-T1 in queued stage",
        },
        {
          seq: 12,
          timestamp: 1732959960,
          kind: "stage_transition",
          actor: "blueprint",
          project_id: "META",
          entity_id: "META-T1",
          message: "verifying -> reviewing (verify passed)",
        },
        {
          seq: 13,
          timestamp: 1732959980,
          kind: "stage_transition",
          actor: "blueprint",
          project_id: "META",
          entity_id: "META-T10",
          message: "Unrelated ticket event",
        },
      ],
      usage: [],
      runs: [
        {
          run_id: "verify-META-T1-12",
          command: "zig build check",
          exit_code: 0,
          duration_ms: 1450,
          stdout: "\u001b[32m[arch-lint] PASSED\u001b[0m\n36/36 tests ok",
          stderr: "",
          file_name: "verify-META-T1-12.json",
          size_bytes: 512,
        },
        {
          run_id: "impl-META-T1-11-try1-agy-impl",
          command: "agy run --prompt ...",
          exit_code: 1,
          duration_ms: 48200,
          stdout: "editing src/runtime/telemetry.zig",
          stderr: "\u001b[31merror: transient compile failure\u001b[0m",
          file_name: "impl-META-T1-11-try1-agy-impl.json",
          size_bytes: 1024,
        },
        {
          run_id: "verify-META-T10-99",
          command: "zig build check",
          exit_code: 0,
          duration_ms: 900,
          stdout: "other ticket",
          stderr: "",
          file_name: "verify-META-T10-99.json",
          size_bytes: 256,
        },
      ],
      receipts: [
        {
          name: "verify-META-T1-12.json",
          size_bytes: 512,
          tail: '{"run_id":"verify-META-T1-12"}',
        },
      ],
    });

    const snap = parseTelemetrySnapshot(zigEmittedJson);
    expect(snap.events).toHaveLength(3);
    expect(snap.events[1]?.message).toBe("verifying -> reviewing (verify passed)");

    expect(snap.runs).toHaveLength(3);
    expect(snap.runs[0]?.run_id).toBe("verify-META-T1-12");
    expect(stripAnsi(snap.runs[0]?.stdout ?? "")).toBe("[arch-lint] PASSED\n36/36 tests ok");
    expect(stripAnsi(snap.runs[1]?.stderr ?? "")).toBe("error: transient compile failure");

    // Per-ticket selectors must match META-T1 without bleeding into META-T10.
    const t1Runs = selectTicketRuns(snap.runs, "META-T1");
    expect(t1Runs.map((r) => r.run_id)).toEqual([
      "verify-META-T1-12",
      "impl-META-T1-11-try1-agy-impl",
    ]);

    const t1Events = selectTicketEvents(snap.events, "META-T1");
    expect(t1Events.map((e) => e.seq)).toEqual([12, 11]);
    expect(t1Events[0]?.message).toBe("verifying -> reviewing (verify passed)");
  });

  test("resolveTelemetryRuns falls back gracefully on legacy receipts-only snapshots", () => {
    const runs = resolveTelemetryRuns({
      receipts: [
        {
          name: "verify-META-T2-5.json",
          size_bytes: 120,
          tail: JSON.stringify({
            run_id: "verify-META-T2-5",
            command: "zig build test",
            exit_code: 0,
            duration_ms: 810,
            stdout: "ok",
            stderr: "",
          }),
        },
        {
          name: "raw.log",
          size_bytes: 18,
          tail: "plain text output\n",
        },
      ],
    });
    expect(runs).toHaveLength(2);
    expect(runs[0]?.command).toBe("zig build test");
    expect(runs[0]?.duration_ms).toBe(810);
    expect(runs[1]?.run_id).toBe("raw.log");
    expect(runs[1]?.stdout).toBe("plain text output\n");
  });
});

describe("selectAgentAlerts", () => {
  test("turns health reasons into alerts; ignores healthy, disabled and unsupported profiles", () => {
    const base = {
      bin: "",
      model: "",
      approval_mode: "",
      print_timeout: "",
      cooldown_secs: 0,
      enabled: true,
    };
    const alerts = selectAgentAlerts(
      {
        profiles: [
          {
            ...base,
            id: "claude-impl",
            kind: "claude",
            cooldown_until: 0,
            unavailable_reason: "auth: API Error: 401",
          },
          {
            ...base,
            id: "goose-impl",
            kind: "goose",
            cooldown_until: 2000,
            unavailable_reason: "quota: reached",
          },
          {
            ...base,
            id: "gemini-impl",
            kind: "gemini",
            cooldown_until: 0,
            unavailable_reason: "missing: execvp failed",
          },
          { ...base, id: "ok", kind: "codex", cooldown_until: 0, unavailable_reason: "" },
          { ...base, id: "agy", kind: "agy", cooldown_until: 2000, unavailable_reason: "quota: x" },
          { ...base, id: "claude-plan", kind: "claude", cooldown_until: 0 },
          {
            ...base,
            id: "off",
            kind: "codex",
            cooldown_until: 0,
            unavailable_reason: "auth: x",
            enabled: false,
          },
        ],
      },
      1000,
    );
    expect(alerts.map((a) => [a.profile_id, a.category])).toEqual([
      ["claude-impl", "auth"],
      ["goose-impl", "quota"],
      ["gemini-impl", "missing"],
      ["claude-plan", "auth"],
    ]);
    expect(alerts[0].fix).toContain("/login");
    expect(alerts[1].retry_at).toBe(2000);
    expect(alerts[1].fix).toBe("");
    expect(alerts[2].fix).toContain("`gemini`");
  });
});

describe("formatUsd", () => {
  test("formats cents as dollars", () => {
    expect(formatUsd(14810)).toBe("$148.10");
    expect(formatUsd(500)).toBe("$5");
    expect(formatUsd(0)).toBe("$0");
    expect(formatUsd(5)).toBe("$0.05");
  });
});
