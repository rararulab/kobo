import type {
  HumanGate,
  IntakeJob,
  LedgerEvent,
  Project,
  ReleaseReceipt,
  SpendProfileTotal,
  SpendReport,
  Ticket,
  TicketStage,
} from "@kobo/sdk";
import { shortSha } from "@kobo/sdk";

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

/** Folds runs of consecutive events with the same kind, entity and message into one row with a count. */
export function collapseEvents(
  events: readonly LedgerEvent[],
  message: (ev: LedgerEvent) => string,
): CollapsedEvent[] {
  const out: CollapsedEvent[] = [];
  for (const ev of events) {
    const prev = out[out.length - 1];
    if (
      prev &&
      prev.ev.kind === ev.kind &&
      prev.ev.entity_id === ev.entity_id &&
      message(prev.ev) === message(ev)
    ) {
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
  "ticket.cancelled": "取消了工单",
  "ticket.held": "暂停了工单",
  "ticket.resumed": "恢复了工单",
  "ticket.retried": "重试了工单",
  "ticket.edited": "修改了工单",
  "ticket.priority_changed": "调整了优先级",
  "ticket.budget_changed": "调整了预算",
  "agent.enabled": "启用了智能体",
  "agent.disabled": "停用了智能体",
  "agent.credential_set": "保存了密钥",
  "agent.credential_cleared": "清除了密钥",
  "planner.invalid_json": "规划结果无效",
  "promotion.failed": "上线实盘失败",
  "promotion.pr_opened": "已开上线 PR",
  "sandbox.rebase_conflict": "合并最新代码有冲突",
  "sandbox.git_config_refused": "拒绝了不安全的 git 配置",
  "budget.daily_cap_reached": "到达每日上限",
  "blueprint.release_unconfigured": "还没配置发布",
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

/** Server error names from the ticket actions API, in words. */
const ACTION_ERROR: Record<string, string> = {
  InvalidTransition: "当前状态下不能这样做",
  TicketNotFound: "工单不存在",
  InvalidRequest: "请求无效",
  UnknownAction: "不支持的操作",
};

export function actionErrorText(err: unknown): string {
  const name = err instanceof Error ? err.message : "未知错误";
  return ACTION_ERROR[name] ? `${ACTION_ERROR[name]}（${name}）` : name;
}

/** A project's daily cap in cents, null when uncapped. Mirrors `engine/billing/budget.zig` `dailyCap`. */
export function dailyCapCents(p: Pick<Project, "id" | "daily_cap_cents">): number | null {
  const cap = p.daily_cap_cents;
  if (cap === undefined || cap === null) return p.id === "META" ? null : 2000;
  return cap === 0 ? null : cap;
}

export interface SpendDay {
  /** "2026-12-08", UTC. */
  day: string;
  cents: number;
  estimated_cents: number;
  /** One segment per project, in `projectOrder`. */
  parts: { project_id: string; cents: number }[];
}

const DAY_S = 86_400;
const isoDay = (unixSec: number) => new Date(unixSec * 1000).toISOString().slice(0, 10);

/** The report as one bar per day of its window (empty days included), oldest first. */
export function spendDays(report: SpendReport, projectOrder: readonly string[]): SpendDay[] {
  const days: SpendDay[] = [];
  const byDay = new Map<string, SpendDay>();
  for (let i = 0; i < report.days; i++) {
    const day = isoDay(report.since + i * DAY_S);
    const d: SpendDay = { day, cents: 0, estimated_cents: 0, parts: [] };
    days.push(d);
    byDay.set(day, d);
  }
  for (const row of report.by_day) {
    const d = byDay.get(row.day);
    if (!d) continue;
    d.cents += row.cents;
    d.estimated_cents += row.estimated_cents;
    d.parts.push({ project_id: row.project_id, cents: row.cents });
  }
  const rank = (id: string) => {
    const i = projectOrder.indexOf(id);
    return i < 0 ? projectOrder.length : i;
  };
  for (const d of days) d.parts.sort((a, b) => rank(a.project_id) - rank(b.project_id));
  return days;
}

export interface ProjectSpend {
  cents: number;
  estimated_cents: number;
  /** Spend on the window's last day (today, UTC). */
  today_cents: number;
}

export function spendByProject(report: SpendReport): Map<string, ProjectSpend> {
  const today = isoDay(report.since + (report.days - 1) * DAY_S);
  const out = new Map<string, ProjectSpend>();
  for (const row of report.by_day) {
    const p = out.get(row.project_id) ?? { cents: 0, estimated_cents: 0, today_cents: 0 };
    p.cents += row.cents;
    p.estimated_cents += row.estimated_cents;
    if (row.day === today) p.today_cents += row.cents;
    out.set(row.project_id, p);
  }
  return out;
}

export const INTAKE_STATUS_LABEL: Record<IntakeJob["status"], string> = {
  pending: "排队中",
  running: "规划中",
  done: "已完成",
  failed: "失败",
};

/** Ticket ids a finished intake created (its `result` is "A-T1,A-T2"; a failed one's is an error). */
export function intakeTicketIds(job: Pick<IntakeJob, "status" | "result">): string[] {
  if (job.status !== "done") return [];
  return job.result
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
}

/** `ticket_id` of the release receipt recording the tag a venture's paper deploy follows. */
export const PAPER_MARKER = "PAPER";

/** The project's newest paper marker (`paper`), or its newest real release. */
export function latestRelease(
  releases: readonly ReleaseReceipt[],
  projectId: string,
  paper: boolean,
): ReleaseReceipt | undefined {
  for (let i = releases.length - 1; i >= 0; i--) {
    const r = releases[i];
    if (r && r.project_id === projectId && (r.ticket_id === PAPER_MARKER) === paper) return r;
  }
  return undefined;
}

const GITHUB = "https://github.com";

/** N from a `[GH#N]` title prefix (the issue a synced ticket came from). */
export function issueNumberFromTitle(title: string): number | null {
  const m = /\[GH#(\d+)\]/.exec(title);
  return m?.[1] ? Number(m[1]) : null;
}

const TITLE_PREFIX =
  /^\s*(?:\[[^\]]*\]\s*|(?:feat|fix|chore|ci|docs|refactor|test|perf|build|style|revert)(?:\([^)]*\))?!?:\s*)+/i;

/** A ticket title for a plain-language line: no `[p0]`, `[GH#12]` or `ci:` tags in front. */
export function plainTitle(title: string): string {
  return title.replace(TITLE_PREFIX, "").trim() || title.trim();
}

/** The ticket's PR: its recorded URL, else one built from the repo slug and PR number. */
export function prHref(t: Pick<Ticket, "pr_url" | "pr_number">, slug?: string): string | null {
  if (t.pr_url) return t.pr_url;
  return slug && t.pr_number ? `${GITHUB}/${slug}/pull/${t.pr_number}` : null;
}

export interface DeliveryStep {
  label: string;
  /** null: the ticket has not reached this step. */
  value: string | null;
  href?: string;
  note?: string;
}

/** 需求 → GitHub issue → 分支 → PR → 发布 → 部署, as far as the ticket got. */
export function deliveryChain(t: Ticket, slug?: string): DeliveryStep[] {
  const titleIssue = issueNumberFromTitle(t.title);
  const issueHref =
    t.issue_url || (slug && titleIssue ? `${GITHUB}/${slug}/issues/${titleIssue}` : "");
  const pr = prHref(t, slug);
  const live = t.stage === "live";
  const merged = live || Boolean(t.release_id);
  const version = t.deployed_version ?? "";
  return [
    { label: "需求", value: t.id },
    {
      label: "GitHub issue",
      value: issueHref ? `#${issueHref.split("/").pop()}` : null,
      href: issueHref || undefined,
    },
    { label: "分支", value: t.branch || null },
    {
      label: "PR",
      value: pr ? `#${t.pr_number || pr.split("/").pop()}` : null,
      href: pr ?? undefined,
      note: pr ? (merged ? "已合并" : "未合并") : undefined,
    },
    {
      label: "发布",
      value: t.release_id || null,
      note: version ? shortSha(version) : undefined,
    },
    { label: "部署", value: live ? "已上线" : null },
  ];
}

/** Spend per provider, highest first: its profiles are one agent to the reader. */
export function spendByProvider(rows: readonly SpendProfileTotal[]): SpendProfileTotal[] {
  const out = new Map<string, SpendProfileTotal>();
  for (const r of rows) {
    const sum = out.get(r.agent_kind);
    if (!sum) {
      out.set(r.agent_kind, { ...r });
      continue;
    }
    sum.cents += r.cents;
    sum.estimated_cents += r.estimated_cents;
    sum.attempts += r.attempts;
  }
  return [...out.values()].sort((a, b) => b.cents - a.cents);
}
