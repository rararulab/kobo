import { describe, expect, test } from "bun:test";
import type { LedgerEvent, Project, ReleaseReceipt, SpendReport, Ticket } from "@kobo/sdk";
import { suggestedTopUpCents } from "../components/gate-card";
import { splitSummaryUrl } from "../components/incidents-view";
import { formatRoute, parseRoute } from "../hooks/use-route";
import {
  addedBudgetFromNote,
  collapseEvents,
  dailyCapCents,
  deliveryChain,
  formatEventTime,
  intakeTicketIds,
  isSpinning,
  issueNumberFromTitle,
  latestRelease,
  needsAttention,
  parseDollarsToCents,
  plainTitle,
  prHref,
  spendByProject,
  spendDays,
} from "./console";

describe("console routes", () => {
  test("round-trip view, ticket and project through the hash", () => {
    const r = { view: "pipeline" as const, ticketId: "META-T3", project: "META" };
    expect(formatRoute(r)).toBe("#/issues/META-T3?project=META");
    expect(parseRoute(formatRoute(r))).toEqual(r);
    expect(parseRoute("#/inbox")).toEqual({ view: "gates", ticketId: "", project: "" });
  });
  test("spend and project pages, with the project id as the second segment", () => {
    expect(parseRoute("#/spend")).toEqual({ view: "spend", ticketId: "", project: "" });
    expect(parseRoute("#/projects")).toEqual({ view: "projects", ticketId: "", project: "" });
    expect(parseRoute("#/projects/TRADER")).toEqual({
      view: "projects",
      ticketId: "TRADER",
      project: "",
    });
    expect(formatRoute({ view: "projects", ticketId: "TRADER", project: "" })).toBe(
      "#/projects/TRADER",
    );
  });
  test("unknown or empty hashes land on the projects overview", () => {
    expect(parseRoute("").view).toBe("overview");
    expect(parseRoute("#/nope").view).toBe("overview");
    expect(parseRoute("#/issues").view).toBe("pipeline");
  });
});

describe("budget top-up", () => {
  test("covers the overspend plus headroom, rounded up to $5", () => {
    const t = { spent_cents: 14810, budget_cents: 2000 } as Ticket;
    expect(suggestedTopUpCents(t)).toBe(14000); // $128.10 over + $10 = $138.10 -> $140
  });
});

describe("incident summary", () => {
  test("splits a trailing URL off the summary", () => {
    expect(splitSummaryUrl("CI failed on main (Gate): https://x/runs/1")).toEqual([
      "CI failed on main (Gate)",
      "https://x/runs/1",
    ]);
    expect(splitSummaryUrl("no link here")).toEqual(["no link here", ""]);
  });
});

describe("event time", () => {
  const now = new Date(2026, 11, 8, 15, 0);
  const at = (...a: [number, number, number, number, number]) => new Date(...a).getTime() / 1000;
  test("today shows only the time", () => {
    expect(formatEventTime(at(2026, 11, 8, 9, 5), now)).toBe("09:05");
  });
  test("yesterday is relative, older days carry the date", () => {
    expect(formatEventTime(at(2026, 11, 7, 0, 36), now)).toBe("昨天 00:36");
    expect(formatEventTime(at(2026, 11, 6, 14, 2), now)).toBe("12-06 14:02");
    expect(formatEventTime(at(2025, 11, 6, 14, 2), now)).toBe("2025-12-06 14:02");
    expect(formatEventTime(0, now)).toBe("");
  });
});

describe("event collapsing", () => {
  const ev = (seq: number, kind: string, message: string) =>
    ({
      seq,
      kind,
      message,
      timestamp: seq,
      actor: "",
      project_id: "",
      entity_id: "",
    }) as LedgerEvent;
  test("folds consecutive identical kind+message only", () => {
    const rows = collapseEvents(
      [ev(5, "a", "x"), ev(4, "a", "x"), ev(3, "a", "x"), ev(2, "b", "x"), ev(1, "a", "x")],
      (e) => e.message ?? "",
    );
    expect(rows.map((r) => [r.ev.seq, r.count])).toEqual([
      [5, 3],
      [2, 1],
      [1, 1],
    ]);
  });
});

describe("attention", () => {
  const now = 1_800_000_000;
  const t = (o: Partial<Ticket>) =>
    ({ stage: "implementing", spent_cents: 0, budget_cents: 500, updated_at: now, ...o }) as Ticket;
  test("flags waiting, failed, over budget and stale open tickets", () => {
    expect(needsAttention(t({}), now)).toBe(false);
    expect(needsAttention(t({ stage: "waiting_human" }), now)).toBe(true);
    expect(needsAttention(t({ stage: "failed" }), now)).toBe(true);
    expect(needsAttention(t({ spent_cents: 501 }), now)).toBe(true);
    expect(needsAttention(t({ updated_at: now - 6 * 3600 - 1 }), now)).toBe(true);
    expect(needsAttention(t({ updated_at: now - 3600 }), now)).toBe(false);
  });
  test("never flags live or cancelled tickets", () => {
    expect(needsAttention(t({ stage: "live", spent_cents: 9999 }), now)).toBe(false);
    expect(needsAttention(t({ stage: "cancelled", updated_at: 1 }), now)).toBe(false);
  });
  test("spinning uses the project's research cap, else 8", () => {
    const p = { blueprint: { max_research_rounds: 2 } } as Project;
    expect(isSpinning({ research_rounds: 3 }, p)).toBe(true);
    expect(isSpinning({ research_rounds: 3 })).toBe(false);
    expect(isSpinning({ research_rounds: 9 })).toBe(true);
  });
});

describe("budget input", () => {
  test("dollars to cents, rejecting empty or non-positive input", () => {
    expect(parseDollarsToCents("140")).toBe(14000);
    expect(parseDollarsToCents("$12.5")).toBe(1250);
    expect(parseDollarsToCents("")).toBeNull();
    expect(parseDollarsToCents("-3")).toBeNull();
    expect(parseDollarsToCents("abc")).toBeNull();
  });
  test("reads the top-up back out of an approval note", () => {
    expect(addedBudgetFromNote("已在 Kobo 控制台批准（追加 $140）")).toBe("$140");
    expect(addedBudgetFromNote("ok")).toBe("");
  });
});

describe("spend chart", () => {
  // 2026-12-06 00:00 UTC, a 3-day window ending 2026-12-08.
  const since = Date.UTC(2026, 11, 6) / 1000;
  const report: SpendReport = {
    days: 3,
    since,
    total_cents: 900,
    estimated_cents: 100,
    estimated_share: 1 / 9,
    by_day: [
      { day: "2026-12-06", project_id: "TRADER", cents: 200, estimated_cents: 0 },
      { day: "2026-12-06", project_id: "META", cents: 300, estimated_cents: 100 },
      { day: "2026-12-08", project_id: "TRADER", cents: 400, estimated_cents: 0 },
    ],
    by_profile: [],
  };
  test("one bar per day, empty days kept, stacked in project order", () => {
    const days = spendDays(report, ["META", "TRADER"]);
    expect(days.map((d) => [d.day, d.cents, d.estimated_cents])).toEqual([
      ["2026-12-06", 500, 100],
      ["2026-12-07", 0, 0],
      ["2026-12-08", 400, 0],
    ]);
    expect(days[0]?.parts.map((p) => p.project_id)).toEqual(["META", "TRADER"]);
  });
  test("per project totals and today's spend", () => {
    const by = spendByProject(report);
    expect(by.get("TRADER")).toEqual({ cents: 600, estimated_cents: 0, today_cents: 400 });
    expect(by.get("META")).toEqual({ cents: 300, estimated_cents: 100, today_cents: 0 });
  });
  test("daily cap mirrors the engine: META uncapped, ventures $20, 0 opts out", () => {
    expect(dailyCapCents({ id: "META" })).toBeNull();
    expect(dailyCapCents({ id: "TRADER" })).toBe(2000);
    expect(dailyCapCents({ id: "TRADER", daily_cap_cents: 0 })).toBeNull();
    expect(dailyCapCents({ id: "META", daily_cap_cents: 500 })).toBe(500);
  });
});

describe("intake and releases", () => {
  test("only a finished intake's result is a ticket list", () => {
    expect(intakeTicketIds({ status: "done", result: "A-T1, A-T2" })).toEqual(["A-T1", "A-T2"]);
    expect(intakeTicketIds({ status: "failed", result: "AgentUnavailable" })).toEqual([]);
  });
  test("paper marker and real releases are told apart, newest wins", () => {
    const r = (ticket_id: string, sha: string) =>
      ({ project_id: "TRADER", ticket_id, candidate_sha: sha }) as ReleaseReceipt;
    const releases = [r("PAPER", "v0.1.0"), r("TRADER-T1", "abc"), r("PAPER", "v0.2.0")];
    expect(latestRelease(releases, "TRADER", true)?.candidate_sha).toBe("v0.2.0");
    expect(latestRelease(releases, "TRADER", false)?.candidate_sha).toBe("abc");
    expect(latestRelease(releases, "META", false)).toBeUndefined();
  });
});

describe("delivery trail", () => {
  const ticket = (o: Partial<Ticket>) =>
    ({ id: "V-T3", title: "Add auth", stage: "implementing", ...o }) as Ticket;

  test("a fresh ticket has only its requirement; every later step is a dash", () => {
    const chain = deliveryChain(ticket({}), "o/r");
    expect(chain.map((s) => s.label)).toEqual([
      "需求",
      "GitHub issue",
      "分支",
      "PR",
      "发布",
      "部署",
    ]);
    expect(chain[0]?.value).toBe("V-T3");
    expect(chain.slice(1).every((s) => s.value === null)).toBe(true);
  });

  test("a live ticket links its issue and merged PR and names its release", () => {
    const chain = deliveryChain(
      ticket({
        stage: "live",
        issue_url: "https://github.com/o/r/issues/12",
        branch: "factory/V-T3",
        pr_url: "https://github.com/o/r/pull/21",
        pr_number: 21,
        release_id: "REL-76",
        deployed_version: "0123456789abcdef",
      }),
    );
    expect(chain[1]).toMatchObject({ value: "#12", href: "https://github.com/o/r/issues/12" });
    expect(chain[2]?.value).toBe("factory/V-T3");
    expect(chain[3]).toMatchObject({
      value: "#21",
      href: "https://github.com/o/r/pull/21",
      note: "已合并",
    });
    expect(chain[4]).toMatchObject({ value: "REL-76", note: "0123456" });
    expect(chain[5]?.value).toBe("已上线");
  });

  test("older tickets fall back to the repo slug, [GH#N] title and PR number", () => {
    const chain = deliveryChain(ticket({ title: "[GH#7] Fix it", pr_number: 9 }), "o/r");
    expect(chain[1]?.href).toBe("https://github.com/o/r/issues/7");
    expect(chain[3]).toMatchObject({ href: "https://github.com/o/r/pull/9", note: "未合并" });
    expect(issueNumberFromTitle("no prefix")).toBeNull();
    expect(prHref({ pr_number: 9 })).toBeNull();
  });

  test("plain titles drop priority, issue and commit-type tags", () => {
    expect(plainTitle("[p0] ci:Kobo CI barrier fix")).toBe("Kobo CI barrier fix");
    expect(plainTitle("[GH#12] 登录页")).toBe("登录页");
    expect(plainTitle("feat(console): projects home")).toBe("projects home");
    expect(plainTitle("Note: keep this")).toBe("Note: keep this");
    expect(plainTitle("[p1]")).toBe("[p1]");
  });
});
