import type { HumanGate, LedgerEvent, Project, Ticket, TicketStage } from "@kobo/sdk";

/** Stages after which nothing more happens to a ticket. */
export const TERMINAL_STAGES: ReadonlySet<TicketStage> = new Set(["live", "cancelled"]);
/** Terminal stages plus `failed`: no feedback or commands make sense here. */
export const CLOSED_STAGES: ReadonlySet<TicketStage> = new Set(["live", "cancelled", "failed"]);

const DEFAULT_MAX_RESEARCH_ROUNDS = 8;
const STALE_SECS = 6 * 3600;

export function isOverBudget(t: Pick<Ticket, "spent_cents" | "budget_cents">): boolean {
  return t.spent_cents > t.budget_cents;
}

/** Research rounds beyond the project's cap: the agent is going in circles. */
export function isSpinning(t: Pick<Ticket, "research_rounds">, project?: Project): boolean {
  const cap = project?.blueprint?.max_research_rounds ?? DEFAULT_MAX_RESEARCH_ROUNDS;
  return t.research_rounds > cap;
}

/** Open tickets a human should look at: waiting, failed, over budget, or quiet for over 6h. */
export function needsAttention(t: Ticket, nowSec: number): boolean {
  if (TERMINAL_STAGES.has(t.stage)) return false;
  if (t.stage === "waiting_human" || t.stage === "failed" || isOverBudget(t)) return true;
  return Boolean(t.updated_at) && nowSec - (t.updated_at ?? 0) > STALE_SECS;
}

const pad = (n: number) => String(n).padStart(2, "0");

/** "14:02" today, "昨天 00:36" yesterday, "12-06 14:02" this year, else "2025-12-06 14:02". */
export function formatEventTime(tsSec: number, now: Date = new Date()): string {
  if (!tsSec) return "";
  const d = new Date(tsSec * 1000);
  const hm = `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  const day = (x: Date) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
  const diffDays = Math.round((day(now) - day(d)) / 86_400_000);
  if (diffDays === 0) return hm;
  if (diffDays === 1) return `昨天 ${hm}`;
  const md = `${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${hm}`;
  return d.getFullYear() === now.getFullYear() ? md : `${d.getFullYear()}-${md}`;
}

export interface CollapsedEvent {
  ev: LedgerEvent;
  count: number;
}

/** Folds runs of consecutive events with the same kind and message into one row with a count. */
export function collapseEvents(
  events: readonly LedgerEvent[],
  message: (ev: LedgerEvent) => string,
): CollapsedEvent[] {
  const out: CollapsedEvent[] = [];
  for (const ev of events) {
    const prev = out[out.length - 1];
    if (prev && prev.ev.kind === ev.kind && message(prev.ev) === message(ev)) {
      prev.count += 1;
    } else {
      out.push({ ev, count: 1 });
    }
  }
  return out;
}

const EVENT_KIND_LABEL: Record<string, string> = {
  "ticket.created": "新建工单",
  "ticket.auto_cancelled": "自动取消",
  "store.merge_conflict": "存储合并冲突",
  "research.recorded": "调研记录",
  "release.recorded": "发布记录",
  "release.pr_merged": "发布 PR 已合并",
  "project.registered": "注册项目",
  "project.updated": "项目更新",
  "planner.decomposed": "需求已拆解",
  "ops.incident_opened": "事故开启",
  "ops.incident_resolved": "事故解决",
  "ops.incident_auto_resolved": "事故自动解决",
  "ops.alert_deduplicated": "告警合并",
  "knowledge.recorded": "知识记录",
  "human.feedback_command": "人工指令",
  "human_gate.opened": "等你决定",
  "human_gate.approved": "已批准",
  "human_gate.rejected": "已驳回",
  "github.pr_opened": "已开 PR",
  "github.pr_merged": "PR 已合并",
  "github.issue_ingested": "导入 Issue",
  "budget.threshold_advisory": "预算提醒",
  "blueprint.transition": "阶段变化",
  "blueprint.implemented": "开发完成",
  "blueprint.implement_failed": "开发失败",
  "blueprint.verified": "验证通过",
  "blueprint.verify_failed": "验证失败",
  "blueprint.reviewed": "评审通过",
  "blueprint.review_rejected": "评审驳回",
  "blueprint.holdout_passed": "留出测试通过",
  "blueprint.holdout_failed": "留出测试失败",
  "blueprint.tamper_blocked": "拦截篡改",
  "blueprint.sha_drift_blocked": "SHA 漂移拦截",
  "blueprint.research_unblocked": "调研解除阻塞",
  "blueprint.live": "已上线",
  "audit.proposals_filed": "审计提案",
  "audit.nightly_completed": "夜间审计完成",
  "acceptance.regression_locked": "锁定回归测试",
  "acceptance.holdout_locked": "锁定留出测试",
};

export function eventKindLabel(kind: string): string {
  return EVENT_KIND_LABEL[kind] ?? kind;
}

/** Dollars typed by a human ("140", "12.5") -> cents, or null when not a positive amount. */
export function parseDollarsToCents(raw: string): number | null {
  const n = Number(raw.trim().replace(/^\$/, ""));
  if (!raw.trim() || !Number.isFinite(n) || n <= 0) return null;
  return Math.round(n * 100);
}

/** The console writes "追加 $140" into a budget approval's note; the gate has no amount field. */
export function addedBudgetFromNote(note: string): string {
  return note.match(/追加 (\$[\d.]+)/)?.[1] ?? "";
}

export function gateMatches(g: HumanGate, ticket: Ticket | undefined, query: string): boolean {
  const q = query.trim().toLowerCase();
  if (!q) return true;
  return [g.prompt, g.ticket_id, ticket?.title ?? ""].some((s) => s.toLowerCase().includes(q));
}

export function eventMatches(ev: LedgerEvent, projectId: string, query: string): boolean {
  if (projectId && ev.project_id !== projectId) return false;
  const q = query.trim().toLowerCase();
  if (!q) return true;
  return [ev.kind, eventKindLabel(ev.kind), ev.message ?? "", ev.entity_id].some((s) =>
    s.toLowerCase().includes(q),
  );
}
