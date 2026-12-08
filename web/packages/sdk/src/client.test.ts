import { describe, expect, test } from "bun:test";
import { KoboClient } from "./client";
import type { SpendReport } from "./types";

describe("@kobo/sdk KoboClient.fetchSpend", () => {
  test("requests the spend window with the bearer token and returns the report", async () => {
    const report: SpendReport = {
      days: 7,
      since: 1_765_152_000,
      total_cents: 40,
      estimated_cents: 10,
      estimated_share: 0.25,
      by_day: [{ day: "2025-12-08", project_id: "V", cents: 40, estimated_cents: 10 }],
      by_profile: [
        {
          profile_id: "claude-impl",
          agent_kind: "claude",
          cents: 30,
          estimated_cents: 0,
          attempts: 1,
        },
      ],
    };
    const client = new KoboClient({
      baseUrl: "https://kobo.example/",
      bearerToken: "t0k",
      fetchImpl: async (url, init) => {
        expect(String(url)).toBe("https://kobo.example/api/v1/spend?days=7");
        expect(new Headers(init?.headers).get("authorization")).toBe("Bearer t0k");
        return new Response(JSON.stringify(report), { status: 200 });
      },
    });
    const out = await client.fetchSpend(7);
    expect(out.estimated_share).toBe(0.25);
    expect(out.by_day[0]?.project_id).toBe("V");
  });

  test("defaults to a 14-day window", async () => {
    let seen = "";
    const client = new KoboClient({
      fetchImpl: async (url) => {
        seen = String(url);
        return new Response("{}", { status: 200 });
      },
    });
    await client.fetchSpend();
    expect(seen).toBe("/api/v1/spend?days=14");
  });
});

describe("@kobo/sdk KoboClient projects", () => {
  test("lists one project's requests and posts its description", async () => {
    const seen: [string, string][] = [];
    const client = new KoboClient({
      fetchImpl: async (url, init) => {
        seen.push([String(url), String(init?.body ?? "")]);
        return new Response('{"jobs":[{"id":7}]}', { status: 200 });
      },
    });
    expect((await client.fetchProjectIntake("A B")).map((j) => j.id)).toEqual([7]);
    await client.describeProject("P", "记账");
    expect(seen).toEqual([
      ["/api/v1/intake?project=A%20B", ""],
      ["/api/v1/projects/description", '{"project_id":"P","description":"记账"}'],
    ]);
  });
});
