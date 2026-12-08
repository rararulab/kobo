import { describe, expect, test } from "bun:test";
import type { Ticket } from "@kobo/sdk";
import { suggestedTopUpCents } from "../components/gate-card";
import { splitSummaryUrl } from "../components/incidents-view";
import { formatRoute, parseRoute } from "../hooks/use-route";

describe("console routes", () => {
  test("round-trip view, ticket and project through the hash", () => {
    const r = { view: "pipeline" as const, ticketId: "META-T3", project: "META" };
    expect(formatRoute(r)).toBe("#/issues/META-T3?project=META");
    expect(parseRoute(formatRoute(r))).toEqual(r);
    expect(parseRoute("#/inbox")).toEqual({ view: "gates", ticketId: "", project: "" });
  });
  test("unknown or empty hashes land on issues", () => {
    expect(parseRoute("").view).toBe("pipeline");
    expect(parseRoute("#/nope").view).toBe("pipeline");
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
