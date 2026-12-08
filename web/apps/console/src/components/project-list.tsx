import {
  type AgentAvailability,
  PROJECT_STATUS_LABEL,
  type ProjectStatus,
  type ProjectStatusResult,
  deriveProjectStatus,
  latestOutcome,
  requirementCounts,
  ticketProgress,
} from "@/lib/overview";
import { cn } from "@/lib/utils";
import {
  type HumanGate,
  type Incident,
  type IntakeJob,
  type Project,
  type ReleaseReceipt,
  type RequirementCounts,
  type Ticket,
  formatUsd,
} from "@kobo/sdk";
import { ChevronDown, ChevronRight } from "lucide-react";
import { useState } from "react";

/** What the project rows on 总览 and 项目 are made from. */
export interface ProjectListData {
  projects: Project[];
  tickets: Ticket[];
  gates: HumanGate[];
  incidents: Incident[];
  releases: ReleaseReceipt[];
  intakeJobs: IntakeJob[];
  /** Counts over all requests; `intakeJobs` has only the newest. */
  requirements?: RequirementCounts[];
  agents: AgentAvailability;
  nowSec: number;
  onOpenProject: (id: string) => void;
  /** The inbox, filtered to one project when given. */
  onOpenInbox: (projectId: string) => void;
}

/** Color only for meaning: green moving, amber waiting, muted red stuck, gray resting. */
const STATUS_DOT: Record<ProjectStatus, string> = {
  active: "var(--state-live)",
  paused: "var(--state-warn)",
  blocked: "var(--state-danger)",
  idle: "var(--faint-foreground)",
};

/** What needs the founder floats up: blocked, then moving, then paused, then idle. */
const STATUS_RANK: Record<ProjectStatus, number> = { blocked: 0, active: 1, paused: 2, idle: 3 };
const COLLAPSE_AFTER = 8;

export function Dot({ color, className }: { color: string; className?: string }) {
  return (
    <span
      className={cn("inline-block h-1.5 w-1.5 shrink-0 rounded-full", className)}
      style={{ background: color }}
    />
  );
}

export interface ProjectRowData {
  proj: Project;
  tickets: Ticket[];
  status: ProjectStatusResult;
  reqs: RequirementCounts;
  pending: number;
}

export function projectRows(d: ProjectListData): ProjectRowData[] {
  return d.projects
    .map((proj) => {
      const tickets = d.tickets.filter((t) => t.project_id === proj.id);
      const gates = d.gates.filter((g) => g.project_id === proj.id);
      const reqs = requirementCounts(d.requirements, d.intakeJobs, tickets, proj.id);
      const status = deriveProjectStatus({
        project: proj,
        tickets,
        gates,
        planning: reqs.planning,
        agents: d.agents,
        nowSec: d.nowSec,
      });
      const pending = gates.filter((g) => g.status === "pending").length;
      return { proj, tickets, status, reqs, pending };
    })
    .sort((a, b) => STATUS_RANK[a.status.status] - STATUS_RANK[b.status.status]);
}

/** One card with a row per project: what it is, how complete it is, what it cost. */
export function ProjectList({ data, rows }: { data: ProjectListData; rows: ProjectRowData[] }) {
  const [showAll, setShowAll] = useState(false);
  const shown = showAll ? rows : rows.slice(0, COLLAPSE_AFTER);
  const inboxColumn = rows.some((r) => r.pending > 0);
  return (
    <div className="divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface">
      {shown.map((r) => (
        <ProjectRow key={r.proj.id} data={data} row={r} inboxColumn={inboxColumn} />
      ))}
      {rows.length > COLLAPSE_AFTER && !showAll ? (
        <button
          type="button"
          onClick={() => setShowAll(true)}
          className="flex w-full cursor-pointer items-center justify-center gap-1 py-3 text-label text-muted-foreground hover:text-foreground"
        >
          显示其余 {rows.length - COLLAPSE_AFTER} 个
          <ChevronDown className="h-3.5 w-3.5" />
        </button>
      ) : null}
    </div>
  );
}

/** "3 个需求，2 个已完成" when the work came from planner requests, else plain counts. */
function progressFact(row: ProjectRowData): string {
  if (row.reqs.total > 0) return `${row.reqs.total} 个需求，${row.reqs.done} 个已完成`;
  const pr = ticketProgress(row.tickets);
  if (pr.total === 0) return "还没有任务";
  const parts: [string, number][] = [
    ["已完成", pr.done],
    ["进行中", pr.active],
    ["排队", pr.queued],
    ["失败", pr.failed],
  ];
  return parts
    .filter(([, n]) => n > 0)
    .map(([l, n]) => `${l} ${n}`)
    .join(" · ");
}

function ProjectRow({
  data,
  row,
  inboxColumn,
}: {
  data: ProjectListData;
  row: ProjectRowData;
  /** Some row has 「待你处理」, so every row keeps room for it and the columns line up. */
  inboxColumn: boolean;
}) {
  const { proj, status } = row;
  const name = proj.name || proj.id;
  const progress = ticketProgress(row.tickets);
  const outcome = latestOutcome(proj.id, row.tickets, data.releases, data.incidents);
  // Why it is stuck leads when there is a why; the progress summary then moves to the third line.
  const progressText = progressFact(row);
  const reasons = status.reasons.join("，");
  const detail = [reasons ? progressText : "", outcome ? `最近：${outcome.text}` : ""]
    .filter(Boolean)
    .join(" · ");
  const over = proj.budget_cents > 0 && proj.spent_cents >= proj.budget_cents * 0.85;
  return (
    <div className="flex flex-col sm:flex-row sm:items-center">
      <button
        type="button"
        onClick={() => data.onOpenProject(proj.id)}
        className="flex min-w-0 flex-1 cursor-pointer flex-col gap-x-4 gap-y-3 px-4 py-3.5 text-left transition-colors duration-150 hover:bg-surface-hover sm:flex-row sm:items-center sm:px-5"
      >
        <div className="flex w-full min-w-0 flex-1 items-center gap-3.5">
          <span className="grid h-8 w-8 shrink-0 place-items-center rounded-lg bg-[var(--seg-track)] text-label font-semibold text-foreground">
            {name.slice(0, 1).toUpperCase()}
          </span>
          <div className="min-w-0 flex-1">
            <div className="truncate text-title-sm font-medium text-foreground">
              <span>{name}</span>
              {proj.description ? (
                <span className="ml-2 text-label font-normal text-muted-foreground">
                  {proj.description}
                </span>
              ) : null}
            </div>
            <div className="flex min-w-0 items-center gap-1.5 text-label text-muted-foreground">
              <Dot color={STATUS_DOT[status.status]} />
              <span className="shrink-0">{PROJECT_STATUS_LABEL[status.status]}</span>
              <span className="shrink-0 text-faint-foreground">·</span>
              <span
                className={cn(
                  "truncate",
                  status.status === "blocked" && "text-[var(--state-danger)]",
                )}
              >
                {reasons || progressText}
              </span>
            </div>
            {detail ? (
              <div
                className={cn(
                  "mt-0.5 truncate text-caption",
                  outcome?.tone === "danger"
                    ? "text-[var(--state-danger)]"
                    : "text-faint-foreground",
                )}
              >
                {detail}
              </div>
            ) : null}
          </div>
        </div>
        <div className="flex w-full shrink-0 items-center gap-3 pl-[46px] sm:w-auto sm:pl-0">
          <div data-testid="progress" className="flex min-w-0 flex-1 flex-col gap-1 sm:w-36">
            <div className="h-1 overflow-hidden rounded-full bg-[var(--seg-track)]">
              <div
                className="h-full rounded-full bg-[var(--state-live)]"
                style={{ width: `${progress.pct}%` }}
              />
            </div>
            <span className="text-caption tabular-nums text-muted-foreground">
              {progress.total > 0
                ? `完成 ${progress.pct}% · ${progress.done}/${progress.total}`
                : "—"}
            </span>
          </div>
          <span className="flex w-32 shrink-0 justify-end">
            <span
              title="已花 / 预算"
              className={cn(
                "rounded-full bg-[var(--seg-track)] px-2.5 py-1 text-caption tabular-nums",
                over ? "text-[var(--state-warn)]" : "text-muted-foreground",
              )}
            >
              {formatUsd(proj.spent_cents)}
              {proj.budget_cents > 0 ? ` / ${formatUsd(proj.budget_cents)}` : ""}
            </span>
          </span>
        </div>
      </button>
      {row.pending > 0 ? (
        <button
          type="button"
          onClick={() => data.onOpenInbox(proj.id)}
          className="mx-4 mb-3 inline-flex shrink-0 cursor-pointer items-center justify-center gap-1 rounded-full bg-[var(--state-warn-soft)] px-3 py-1 text-label font-medium text-[var(--state-warn)] transition-opacity hover:opacity-80 sm:mx-0 sm:mr-5 sm:mb-0 sm:w-28"
        >
          待你处理 {row.pending}
          <ChevronRight className="h-3.5 w-3.5" />
        </button>
      ) : inboxColumn ? (
        <span aria-hidden className="mr-5 hidden w-28 shrink-0 sm:block" />
      ) : null}
    </div>
  );
}
