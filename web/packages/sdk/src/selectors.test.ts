import { describe, expect, test } from "bun:test";
import { KoboClient } from "./client";
import {
  createEmptyTelemetry,
  filterTickets,
  getEventMessage,
  groupTicketsByStage,
  isProfileCoolingDown,
  isShaPinned,
  parseReceiptRun,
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
});
