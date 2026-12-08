import { describe, expect, test } from "bun:test";
import type { HumanGate, Incident, IntakeJob, Project, ReleaseReceipt, Ticket } from "@kobo/sdk";
import {
  type ProjectStatusInput,
  deriveProjectStatus,
  factorySentence,
  latestOutcome,
  mergeIntakeJobs,
  projectRequirements,
  requirementCounts,
  shortDay,
  ticketProgress,
  todaySpentCents,
  unlinkedTickets,
} from "./overview";

const tk = (id: string, stage: Ticket["stage"], extra: Partial<Ticket> = {}) =>
  ({ id, project_id: "P", title: `title ${id}`, stage, ...extra }) as Ticket;

const NOW = 20_000 * 86_400 + 3600;

const base = (over: Partial<ProjectStatusInput> = {}): ProjectStatusInput => ({
  project: { id: "P", budget_cents: 5000, spent_cents: 100 },
  tickets: [],
  gates: [],
  planning: 0,
  agents: { enabled: 2, connected: 2, available: 2 },
  nowSec: NOW,
  ...over,
});

const gate = (over: Partial<HumanGate>) =>
  ({
    ticket_id: "",
    status: "pending",
    category: "billing_budget",
    prompt: "",
    ...over,
  }) as HumanGate;

describe("ticket progress", () => {
  test("live counts as done, cancelled is excluded, the rest split by stage", () => {
    const p = ticketProgress([
      tk("a", "live"),
      tk("b", "live"),
      tk("c", "cancelled"),
      tk("d", "queued"),
      tk("e", "failed"),
      tk("f", "implementing"),
      tk("g", "waiting_human"),
    ]);
    expect(p).toEqual({ done: 2, active: 2, queued: 1, failed: 1, total: 6, pct: 33 });
  });
  test("nothing to do is 0%, not NaN", () => {
    expect(ticketProgress([tk("c", "cancelled")]).pct).toBe(0);
  });
});

describe("requirements", () => {
  const job = (id: number, status: IntakeJob["status"], result: string, project_id = "P") =>
    ({ id, project_id, requirement: `need ${id}\nmore`, status, result }) as IntakeJob;
  const tickets = [
    tk("P-T1", "live"),
    tk("P-T2", "live"),
    tk("P-T3", "implementing"),
    tk("P-T4", "cancelled"),
    tk("P-T9", "queued"),
  ];

  test("each intake becomes a requirement with its tickets, newest first", () => {
    const reqs = projectRequirements(
      [
        job(1, "done", "P-T1,P-T2"),
        job(2, "done", "P-T3"),
        job(3, "running", ""),
        job(4, "done", "X-T1", "X"),
      ],
      tickets,
      "P",
    );
    expect(reqs.map((r) => [r.job.id, r.state, r.title])).toEqual([
      [3, "planning", "need 3"],
      [2, "active", "need 2"],
      [1, "done", "need 1"],
    ]);
    expect(reqs[2]?.progress.done).toBe(2);
    expect(unlinkedTickets(tickets, reqs).map((t) => t.id)).toEqual(["P-T4", "P-T9"]);
  });
  test("counts come from the snapshot, or from its newest jobs on an older node", () => {
    const jobs = [job(1, "done", "P-T1,P-T2"), job(2, "done", "P-T3"), job(3, "pending", "")];
    const sent = { project_id: "P", total: 40, done: 31, planning: 2 };
    expect(requirementCounts([sent], jobs, tickets, "P")).toEqual(sent);
    expect(requirementCounts(undefined, jobs, tickets, "P")).toEqual({
      project_id: "P",
      total: 3,
      done: 1,
      planning: 1,
    });
  });
  test("the live snapshot's copy of a job wins over the fetched list", () => {
    const merged = mergeIntakeJobs(
      [job(2, "running", ""), job(1, "done", "P-T1")],
      [job(3, "pending", ""), job(2, "done", "P-T3")],
    );
    expect(projectRequirements(merged, tickets, "P").map((r) => [r.job.id, r.state])).toEqual([
      [3, "planning"],
      [2, "active"],
      [1, "done"],
    ]);
  });
  test("failed plans and fully cancelled plans say so", () => {
    const reqs = projectRequirements(
      [job(1, "failed", "PlannerError"), job(2, "done", "P-T4")],
      tickets,
      "P",
    );
    expect(reqs.map((r) => r.state)).toEqual(["cancelled", "plan_failed"]);
  });
});

describe("project status", () => {
  test("no open work is idle; open work is active", () => {
    expect(deriveProjectStatus(base({ tickets: [tk("a", "live")] })).status).toBe("idle");
    expect(deriveProjectStatus(base({ tickets: [tk("a", "implementing")] })).status).toBe("active");
    expect(deriveProjectStatus(base({ planning: 1 })).status).toBe("active");
  });
  test("pending gates and failed tickets block, with reasons", () => {
    const r = deriveProjectStatus(
      base({ tickets: [tk("a", "failed")], gates: [gate({}), gate({ status: "approved" })] }),
    );
    expect(r).toEqual({ status: "blocked", reasons: ["1 个决定等你处理", "1 个工单失败"] });
  });
  test("spent budget, a reached daily cap or no healthy agent block open work only", () => {
    const work = [tk("a", "implementing")];
    const broke = { id: "P", budget_cents: 5000, spent_cents: 5000 };
    expect(deriveProjectStatus(base({ project: broke, tickets: work })).reasons).toEqual([
      "总预算已用完",
    ]);
    expect(deriveProjectStatus(base({ project: broke })).status).toBe("idle");
    expect(
      deriveProjectStatus(
        base({ project: { ...broke, blueprint: { soft_budget: true } }, tickets: work }),
      ).status,
    ).toBe("active");
    const capped = {
      id: "V",
      budget_cents: 0,
      spent_cents: 0,
      day_spent_cents: 2000,
      spend_day: 20_000,
    };
    expect(deriveProjectStatus(base({ project: capped, tickets: work })).reasons).toEqual([
      "今日花费已达上限",
    ]);
    expect(
      deriveProjectStatus(base({ project: { ...capped, spend_day: 19_999 }, tickets: work }))
        .status,
    ).toBe("active");
    expect(
      deriveProjectStatus(
        base({ tickets: work, agents: { enabled: 2, connected: 2, available: 0 } }),
      ).reasons,
    ).toEqual(["智能体都不可用"]);
  });
  test("no agent connected pauses open work", () => {
    const r = deriveProjectStatus(
      base({ tickets: [tk("a", "queued")], agents: { enabled: 0, connected: 0, available: 0 } }),
    );
    expect(r).toEqual({ status: "paused", reasons: ["还没有接入智能体"] });
    // Enabled but none logged in is the same: nothing to fix but connecting one.
    const unlogged = deriveProjectStatus(
      base({ tickets: [tk("a", "queued")], agents: { enabled: 6, connected: 0, available: 0 } }),
    );
    expect(unlogged).toEqual(r);
  });
  test("holding every open ticket pauses rather than blocks", () => {
    const held = gate({ ticket_id: "a", category: "strategic_decision", prompt: "On hold busy" });
    const r = deriveProjectStatus(base({ tickets: [tk("a", "waiting_human")], gates: [held] }));
    expect(r).toEqual({ status: "paused", reasons: ["你暂停了 1 个工单"] });
    const mixed = deriveProjectStatus(
      base({ tickets: [tk("a", "waiting_human"), tk("b", "implementing")], gates: [held] }),
    );
    expect(mixed.status).toBe("active");
  });
});

describe("factory sentence", () => {
  const agents = { enabled: 2, connected: 2, available: 2 };
  const none = { pendingGates: 0, activeRuns: 0 };
  test("no agent connected or none healthy says the factory stopped", () => {
    expect(
      factorySentence({
        statuses: ["active"],
        ...none,
        agents: { enabled: 0, connected: 0, available: 0 },
      }),
    ).toBe("还没有接入智能体，工厂停下了。");
    expect(
      factorySentence({
        statuses: [],
        ...none,
        agents: { enabled: 6, connected: 0, available: 0 },
      }),
    ).toBe("还没有接入智能体，工厂停下了。");
    expect(
      factorySentence({
        statuses: [],
        ...none,
        agents: { enabled: 2, connected: 2, available: 0 },
      }),
    ).toBe("智能体都不可用，工厂停下了。");
  });
  test("names what is moving and what waits for the founder", () => {
    expect(
      factorySentence({
        statuses: ["active", "blocked", "idle"],
        pendingGates: 1,
        activeRuns: 2,
        agents,
      }),
    ).toBe("1 个项目在推进，智能体正在跑 2 个任务，1 个项目受阻，1 件事等你决定。");
    expect(factorySentence({ statuses: ["idle"], ...none, agents })).toBe(
      "所有项目都空闲，点「新需求」让工厂开工。",
    );
  });
});

describe("latest outcome and spend", () => {
  const now = new Date(2026, 11, 8, 12);
  const sec = (d: Date) => Math.floor(d.getTime() / 1000);
  test("shortDay", () => {
    expect(shortDay(sec(new Date(2026, 11, 8, 1)), now)).toBe("今天");
    expect(shortDay(sec(new Date(2026, 11, 7, 23)), now)).toBe("昨天");
    expect(shortDay(sec(new Date(2026, 10, 30, 9)), now)).toBe("11-30");
  });
  test("names the newest release by its ticket, else the newest live ticket", () => {
    const tickets = [
      tk("P-T1", "live", { title: "登录页", updated_at: sec(new Date(2026, 11, 1)) }),
      tk("P-T2", "live", { title: "支付", updated_at: sec(new Date(2026, 11, 5)) }),
    ];
    expect(latestOutcome("P", tickets, [], [], now)).toEqual({
      text: "12-05 交付：支付",
      tone: "live",
    });
    const rel = (status: ReleaseReceipt["status"], ticket_id: string) =>
      ({
        project_id: "P",
        ticket_id,
        status,
        created_at: sec(new Date(2026, 11, 7)),
        note: "",
      }) as ReleaseReceipt;
    expect(latestOutcome("P", tickets, [rel("released", "P-T1")], [], now)?.text).toBe(
      "昨天 上线了：登录页",
    );
    expect(latestOutcome("P", [], [rel("released", "PAPER")], [], now)).toBeNull();
  });
  test("a failed release leads only while unresolved and newer than the last delivery", () => {
    const rel = (status: ReleaseReceipt["status"], ticket_id: string, day: number) =>
      ({
        project_id: "P",
        ticket_id,
        status,
        created_at: sec(new Date(2026, 11, day)),
        note: "Rollback hook failed",
      }) as ReleaseReceipt;
    const doing = [tk("P-T3", "failed", { title: "[p0] ci: 支付" })];
    expect(latestOutcome("P", doing, [rel("rollback_failed", "P-T3", 7)], [], now)).toEqual({
      text: "昨天 上线出了问题，自动撤回也没成功：支付",
      tone: "danger",
    });
    // Its ticket went live since: the delivery leads.
    const fixed = [tk("P-T3", "live", { title: "[GH#12] 支付", updated_at: sec(now) })];
    expect(latestOutcome("P", fixed, [rel("rollback_failed", "P-T3", 7)], [], now)).toEqual({
      text: "今天 交付：支付",
      tone: "live",
    });
    // An older failure under a newer release, or a newer delivered ticket, is history.
    const old = [rel("rolled_back", "P-T3", 3), rel("released", "P-T4", 5)];
    expect(latestOutcome("P", doing, old, [], now)?.tone).toBe("live");
    const newer = [...doing, tk("P-T5", "live", { title: "导出", updated_at: sec(now) })];
    expect(latestOutcome("P", newer, [rel("rollback_failed", "P-T3", 7)], [], now)?.text).toBe(
      "今天 交付：导出",
    );
  });
  test("a failed rollback is over once its incident is", () => {
    // Production: REL-424 rolled back a commit, not a ticket. CI recovered, so INC-7 was resolved
    // and its ticket META-T11 cancelled, with no delivery since.
    const tickets = (stage: Ticket["stage"]) => [
      tk("P-T10", "live", { title: "导出", updated_at: sec(new Date(2026, 10, 30)) }),
      tk("P-T11", stage, { title: "[p0] ci:Deploy Web", updated_at: sec(new Date(2026, 11, 7)) }),
    ];
    const rollback = (sha: string, day: number) =>
      ({
        project_id: "P",
        ticket_id: "AUTO-ROLLBACK",
        candidate_sha: sha,
        status: "rollback_failed",
        created_at: sec(new Date(2026, 11, day)),
        note: "Rollback hook failed",
      }) as ReleaseReceipt;
    const inc = (sha: string, status: Incident["status"]) =>
      ({
        project_id: "P",
        release_sha: sha,
        severity: "p0",
        status,
        ticket_id: "P-T11",
      }) as Incident;
    const outcome = (stage: Ticket["stage"], rels: ReleaseReceipt[], incs: Incident[]) =>
      latestOutcome("P", tickets(stage), rels, incs, now);
    const delivered = { text: "11-30 交付：导出", tone: "live" } as const;
    expect(outcome("cancelled", [rollback("a", 7)], [inc("a", "resolved")])).toEqual(delivered);
    expect(outcome("cancelled", [rollback("a", 7)], [inc("a", "open")])).toEqual(delivered);
    expect(outcome("implementing", [rollback("a", 7)], [inc("a", "resolved")])).toEqual(delivered);

    // Still open: it leads, also under a newer failure that is over or a newer delivery.
    const unresolved = {
      text: "12-06 上线出了问题，自动撤回也没成功：Deploy Web",
      tone: "danger",
    } as const;
    const open = [inc("a", "open"), inc("b", "resolved")];
    const rels = [rollback("a", 6), rollback("b", 7)];
    expect(outcome("implementing", rels, open)).toEqual(unresolved);
    const shipped = { ...rollback("c", 8), ticket_id: "P-T10", status: "released" } as const;
    expect(outcome("implementing", [...rels, shipped], open)).toEqual(unresolved);
    // Nothing links it to an incident: it shows until something newer is delivered.
    expect(outcome("cancelled", [rollback("a", 7)], [])?.text).toBe(
      "昨天 上线出了问题，自动撤回也没成功",
    );
  });
  test("a failed release of a cancelled ticket is over", () => {
    const failed = {
      project_id: "P",
      ticket_id: "P-T1",
      status: "rolled_back",
      created_at: sec(now),
      note: "",
    } as ReleaseReceipt;
    expect(latestOutcome("P", [tk("P-T1", "cancelled")], [failed], [], now)).toBeNull();
    expect(latestOutcome("P", [tk("P-T1", "failed")], [failed], [], now)?.tone).toBe("danger");
  });
  test("today's spend only counts projects whose day counter is today", () => {
    const ps = [
      { day_spent_cents: 120, spend_day: 20_000 },
      { day_spent_cents: 999, spend_day: 19_999 },
      {},
    ] as Project[];
    expect(todaySpentCents(ps, NOW)).toBe(120);
  });
});
