import { PAPER_MARKER, dailyCapCents, intakeTicketIds, plainTitle } from "@/lib/console";
import type {
  HumanGate,
  IntakeJob,
  Project,
  ReleaseReceipt,
  RequirementCounts,
  Ticket,
  TicketStage,
} from "@kobo/sdk";

/** Done vs total for a set of tickets. Live counts as done; cancelled is left out entirely. */
export interface Progress {
  done: number;
  /** In flight: researching through releasing, plus waiting on a human. */
  active: number;
  queued: number;
  failed: number;
  /** Every ticket except cancelled ones. */
  total: number;
  /** 0..100, rounded down so 99.6% never shows as done. */
  pct: number;
}

export function ticketProgress(tickets: readonly Pick<Ticket, "stage">[]): Progress {
  const p = { done: 0, active: 0, queued: 0, failed: 0, total: 0, pct: 0 };
  for (const t of tickets) {
    if (t.stage === "cancelled") continue;
    p.total += 1;
    if (t.stage === "live") p.done += 1;
    else if (t.stage === "queued") p.queued += 1;
    else if (t.stage === "failed") p.failed += 1;
    else p.active += 1;
  }
  p.pct = p.total > 0 ? Math.floor((p.done / p.total) * 100) : 0;
  return p;
}

export type RequirementState = "planning" | "plan_failed" | "active" | "done" | "cancelled";

/** One 需求: a planner intake and the tickets it became. */
export interface Requirement {
  job: IntakeJob;
  /** First line of what the founder asked for. */
  title: string;
  tickets: Ticket[];
  progress: Progress;
  state: RequirementState;
}

/** The project's planner requests (newest first), each with its tickets and progress. */
export function projectRequirements(
  jobs: readonly IntakeJob[],
  tickets: readonly Ticket[],
  projectId: string,
): Requirement[] {
  const byId = new Map(tickets.map((t) => [t.id, t]));
  return jobs
    .filter((j) => j.project_id === projectId)
    .sort((a, b) => b.id - a.id)
    .map((job) => {
      const reqTickets = intakeTicketIds(job)
        .map((id) => byId.get(id))
        .filter((t): t is Ticket => t !== undefined);
      const progress = ticketProgress(reqTickets);
      const state: RequirementState =
        job.status === "pending" || job.status === "running"
          ? "planning"
          : job.status === "failed"
            ? "plan_failed"
            : progress.total === 0
              ? reqTickets.length > 0
                ? "cancelled"
                : "planning"
              : progress.done === progress.total
                ? "done"
                : "active";
      return {
        job,
        title: job.requirement.split("\n")[0] ?? "",
        tickets: reqTickets,
        progress,
        state,
      };
    });
}

/** The project's counts from the snapshot; an older node sends none, so count its newest jobs. */
export function requirementCounts(
  counts: readonly RequirementCounts[] | undefined,
  jobs: readonly IntakeJob[],
  tickets: readonly Ticket[],
  projectId: string,
): RequirementCounts {
  const sent = counts?.find((c) => c.project_id === projectId);
  if (sent) return sent;
  const reqs = projectRequirements(jobs, tickets, projectId);
  return {
    project_id: projectId,
    total: reqs.length,
    done: reqs.filter((r) => r.state === "done").length,
    planning: reqs.filter((r) => r.job.status === "pending" || r.job.status === "running").length,
  };
}

/** A project's full request list with the live snapshot's newest jobs on top, one per id. */
export function mergeIntakeJobs(
  full: readonly IntakeJob[],
  recent: readonly IntakeJob[],
): IntakeJob[] {
  return [...new Map([...full, ...recent].map((j) => [j.id, j])).values()];
}

/** Tickets that came from none of the listed requirements (GitHub issues, manual, older intakes). */
export function unlinkedTickets(
  tickets: readonly Ticket[],
  reqs: readonly Requirement[],
): Ticket[] {
  const linked = new Set(reqs.flatMap((r) => r.tickets.map((t) => t.id)));
  return tickets.filter((t) => !linked.has(t.id));
}

/** A founder's "hold" opens a pending strategic gate whose prompt starts "On hold". */
export function isHoldGate(g: Pick<HumanGate, "status" | "category" | "prompt">): boolean {
  return (
    g.status === "pending" && g.category === "strategic_decision" && g.prompt.startsWith("On hold")
  );
}

export type ProjectStatus = "active" | "idle" | "blocked" | "paused";

export const PROJECT_STATUS_LABEL: Record<ProjectStatus, string> = {
  active: "进行中",
  idle: "空闲",
  blocked: "受阻",
  paused: "暂停",
};

export interface AgentAvailability {
  /** Enabled agent profiles. */
  enabled: number;
  /** Enabled profiles with a working login or key. 0 means the factory cannot run at all. */
  connected: number;
  /** Connected profiles without a health alert. */
  available: number;
}

export interface ProjectStatusInput {
  project: Pick<
    Project,
    | "id"
    | "budget_cents"
    | "spent_cents"
    | "daily_cap_cents"
    | "day_spent_cents"
    | "spend_day"
    | "blueprint"
  >;
  /** This project's tickets. */
  tickets: readonly Pick<Ticket, "id" | "stage">[];
  /** This project's gates (any status). */
  gates: readonly Pick<HumanGate, "ticket_id" | "status" | "category" | "prompt">[];
  /** This project's requests still waiting for a plan. */
  planning: number;
  agents: AgentAvailability;
  nowSec: number;
}

export interface ProjectStatusResult {
  status: ProjectStatus;
  /** Why it is blocked or paused, in words; empty otherwise. */
  reasons: string[];
}

const utcDay = (unixSec: number) => Math.floor(unixSec / 86_400);

/**
 * 受阻 when the founder or the node must act: a pending gate, a failed ticket, the budget or
 * daily cap spent, or every agent unhealthy. 暂停 when nothing can move by choice or setup: no
 * agent connected, or every open ticket held. Otherwise 进行中 with open work, else 空闲.
 */
export function deriveProjectStatus(input: ProjectStatusInput): ProjectStatusResult {
  const { project: p, agents } = input;
  const pending = input.gates.filter((g) => g.status === "pending");
  const held = new Set(pending.filter(isHoldGate).map((g) => g.ticket_id));
  const open = input.tickets.filter(
    (t) => t.stage !== "live" && t.stage !== "cancelled" && t.stage !== "failed",
  );
  const hasWork = open.length > 0 || input.planning > 0;

  const blocked: string[] = [];
  const decisions = pending.length - held.size;
  if (decisions > 0) blocked.push(`${decisions} 个决定等你处理`);
  const failed = input.tickets.filter((t) => t.stage === "failed").length;
  if (failed > 0) blocked.push(`${failed} 个工单失败`);
  if (hasWork) {
    const soft = p.blueprint?.soft_budget ?? false;
    if (!soft && p.budget_cents > 0 && p.spent_cents >= p.budget_cents)
      blocked.push("总预算已用完");
    const cap = dailyCapCents(p);
    if (cap !== null && p.spend_day === utcDay(input.nowSec) && (p.day_spent_cents ?? 0) >= cap) {
      blocked.push("今日花费已达上限");
    }
    if (agents.connected > 0 && agents.available === 0) blocked.push("智能体都不可用");
  }
  if (blocked.length > 0) return { status: "blocked", reasons: blocked };

  if (hasWork && agents.connected === 0) {
    return { status: "paused", reasons: ["还没有接入智能体"] };
  }
  if (open.length > 0 && input.planning === 0 && open.every((t) => held.has(t.id))) {
    return { status: "paused", reasons: [`你暂停了 ${open.length} 个工单`] };
  }
  return { status: hasWork ? "active" : "idle", reasons: [] };
}

const pad = (n: number) => String(n).padStart(2, "0");

/** "今天", "昨天", else "12-07" (local time). */
export function shortDay(tsSec: number, now: Date = new Date()): string {
  const d = new Date(tsSec * 1000);
  const day = (x: Date) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
  const diff = Math.round((day(now) - day(d)) / 86_400_000);
  if (diff === 0) return "今天";
  if (diff === 1) return "昨天";
  return `${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

export interface Outcome {
  text: string;
  tone: "live" | "danger";
}

const FAILED_VERB: Record<string, string> = {
  rolled_back: "上线后出了问题，已自动撤回：",
  rollback_failed: "上线出了问题，自动撤回也没成功：",
};

/**
 * The project's newest result in words: its latest delivery (a release, or a ticket that went
 * live). A failed release leads only while it is unresolved: newer than that delivery and its
 * ticket not live since.
 */
export function latestOutcome(
  projectId: string,
  tickets: readonly Ticket[],
  releases: readonly ReleaseReceipt[],
  now: Date = new Date(),
): Outcome | null {
  const mine = releases.filter((r) => r.project_id === projectId && r.ticket_id !== PAPER_MARKER);
  const titleOf = (r: ReleaseReceipt) =>
    plainTitle(tickets.find((x) => x.id === r.ticket_id)?.title || r.note || r.ticket_id);
  const day = (ts: number | undefined) => (ts ? `${shortDay(ts, now)} ` : "");

  const lastIndex = (ok: (r: ReleaseReceipt) => boolean) => {
    for (let i = mine.length - 1; i >= 0; i--) if (ok(mine[i] as ReleaseReceipt)) return i;
    return -1;
  };
  const releasedAt = lastIndex((r) => r.status === "released");
  const failedAt = lastIndex((r) => r.status in FAILED_VERB);
  const rel = mine[releasedAt];
  const live = tickets
    .filter((t) => t.project_id === projectId && t.stage === "live")
    .sort((a, b) => (b.updated_at ?? 0) - (a.updated_at ?? 0))[0];
  const deliveredAt = Math.max(rel?.created_at ?? 0, live?.updated_at ?? 0);

  const failed = mine[failedAt];
  if (failed && failedAt > releasedAt && (failed.created_at ?? 0) >= deliveredAt) {
    const fixed = tickets.some((t) => t.id === failed.ticket_id && t.stage === "live");
    if (!fixed) {
      const verb = FAILED_VERB[failed.status] ?? "";
      return { text: `${day(failed.created_at)}${verb}${titleOf(failed)}`, tone: "danger" };
    }
  }
  if (rel && (rel.created_at ?? 0) >= (live?.updated_at ?? 0)) {
    return { text: `${day(rel.created_at)}上线了：${titleOf(rel)}`, tone: "live" };
  }
  if (!live) return null;
  return { text: `${day(live.updated_at)}交付：${plainTitle(live.title)}`, tone: "live" };
}

export interface FactorySummary {
  statuses: readonly ProjectStatus[];
  pendingGates: number;
  activeRuns: number;
  agents: AgentAvailability;
}

/** What the factory is doing right now, as one plain sentence for the live strip. */
export function factorySentence(s: FactorySummary): string {
  if (s.agents.connected === 0) return "还没有接入智能体，工厂停下了。";
  if (s.agents.available === 0) return "智能体都不可用，工厂停下了。";
  const count = (st: ProjectStatus) => s.statuses.filter((x) => x === st).length;
  const parts: string[] = [];
  if (count("active") > 0) parts.push(`${count("active")} 个项目在推进`);
  if (s.activeRuns > 0) parts.push(`智能体正在跑 ${s.activeRuns} 个任务`);
  if (count("blocked") > 0) parts.push(`${count("blocked")} 个项目受阻`);
  if (s.pendingGates > 0) parts.push(`${s.pendingGates} 件事等你决定`);
  if (parts.length === 0) {
    return s.statuses.length === 0 ? "还没有项目。" : "所有项目都空闲，点「新需求」让工厂开工。";
  }
  return `${parts.join("，")}。`;
}

/** Tickets being worked on at each workshop of the street: 发现, 开发, 验证, 上线. Queued and parked
 *  tickets are not work in progress, and without a usable agent nothing is. */
export function streetCounts(
  tickets: readonly Pick<Ticket, "stage">[],
  planning: number,
  agents: Pick<AgentAvailability, "available">,
): number[] {
  if (agents.available === 0) return [0, 0, 0, 0];
  const at = (...stages: TicketStage[]) => tickets.filter((t) => stages.includes(t.stage)).length;
  return [
    at("researching") + planning,
    at("implementing"),
    at("verifying", "reviewing", "holdout"),
    at("releasing"),
  ];
}
