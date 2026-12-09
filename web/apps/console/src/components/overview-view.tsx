import { NoProjects } from "@/components/no-projects";
import {
  type AgentAvailability,
  PROJECT_STATUS_LABEL,
  type ProjectStatus,
  type ProjectStatusResult,
  deriveProjectStatus,
  factorySentence,
  latestOutcome,
  requirementCounts,
  ticketProgress,
  todaySpentCents,
} from "@/lib/overview";
import { cn } from "@/lib/utils";
import {
  type HumanGate,
  type IntakeJob,
  type Project,
  type ReleaseReceipt,
  type RequirementCounts,
  type Ticket,
  formatUsd,
} from "@kobo/sdk";
import { ArrowRight, ChevronDown, ChevronRight } from "lucide-react";
import { type ReactNode, useState } from "react";

interface OverviewViewProps {
  projects: Project[];
  tickets: Ticket[];
  gates: HumanGate[];
  releases: ReleaseReceipt[];
  intakeJobs: IntakeJob[];
  /** Counts over all requests; `intakeJobs` has only the newest. */
  requirements?: RequirementCounts[];
  inCluster: boolean;
  agents: AgentAvailability;
  /** Agent runs in flight right now. */
  activeRuns: number;
  nowSec: number;
  onOpenProject: (id: string) => void;
  /** The inbox, filtered to one project when given. */
  onOpenInbox: (projectId: string) => void;
  onOpenAgents: () => void;
  onOpenSpend: () => void;
}

/** Color only for meaning: green moving, amber waiting, muted red stuck, gray resting. */
export const STATUS_DOT: Record<ProjectStatus, string> = {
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

export function ProjectInitial({ name }: { name: string }) {
  return (
    <span className="grid h-8 w-8 shrink-0 place-items-center rounded-lg bg-[var(--seg-track)] text-label font-semibold text-foreground">
      {name.slice(0, 1).toUpperCase()}
    </span>
  );
}

function BigNumber({
  value,
  label,
  tone,
  onClick,
}: {
  value: ReactNode;
  label: string;
  tone?: string;
  onClick: () => void;
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      className="flex cursor-pointer flex-col items-start rounded-lg px-2 py-1 text-left transition-colors duration-150 hover:bg-surface-hover"
    >
      <span
        className="text-figure font-semibold tabular-nums text-foreground"
        style={tone ? { color: tone } : undefined}
      >
        {value}
      </span>
      <span className="text-caption text-muted-foreground">{label}</span>
    </button>
  );
}

interface Row {
  proj: Project;
  tickets: Ticket[];
  status: ProjectStatusResult;
  reqs: RequirementCounts;
  pending: number;
}

/** The landing page: every project, how far along it is, and whether it needs the founder. */
export function OverviewView(p: OverviewViewProps) {
  const [showAll, setShowAll] = useState(false);
  const pendingGates = p.gates.filter((g) => g.status === "pending").length;
  const { enabled, connected, available } = p.agents;
  const rows: Row[] = p.projects
    .map((proj) => {
      const tickets = p.tickets.filter((t) => t.project_id === proj.id);
      const gates = p.gates.filter((g) => g.project_id === proj.id);
      const reqs = requirementCounts(p.requirements, p.intakeJobs, tickets, proj.id);
      const status = deriveProjectStatus({
        project: proj,
        tickets,
        gates,
        planning: reqs.planning,
        agents: p.agents,
        nowSec: p.nowSec,
      });
      const pending = gates.filter((g) => g.status === "pending").length;
      return { proj, tickets, status, reqs, pending };
    })
    .sort((a, b) => STATUS_RANK[a.status.status] - STATUS_RANK[b.status.status]);
  const shown = showAll ? rows : rows.slice(0, COLLAPSE_AFTER);
  const liveColor =
    enabled === 0 || available === 0
      ? "var(--state-danger)"
      : available < enabled
        ? "var(--state-warn)"
        : "var(--state-live)";

  return (
    <div className="flex flex-col gap-8">
      <section aria-label="实时">
        <div className="mb-2 flex items-center gap-2 px-1 text-label">
          <Dot color={liveColor} />
          <span className="text-muted-foreground">实时 · 工厂正在做什么</span>
        </div>
        <div className="flex flex-col gap-4 rounded-2xl border border-surface-border bg-surface px-5 py-4 sm:flex-row sm:items-center">
          <p className="min-w-0 flex-1 text-body text-foreground">
            {factorySentence({
              statuses: rows.map((r) => r.status.status),
              pendingGates,
              activeRuns: p.activeRuns,
              agents: p.agents,
            })}
            {connected === 0 ? (
              <button
                type="button"
                onClick={p.onOpenAgents}
                className="ml-2 inline-flex cursor-pointer items-center gap-0.5 font-medium text-foreground underline-offset-4 hover:underline"
              >
                去接入
                <ArrowRight className="h-3.5 w-3.5" />
              </button>
            ) : null}
          </p>
          <div className="flex shrink-0 gap-4">
            <BigNumber
              value={`${available}/${enabled}`}
              label="可用智能体"
              tone={liveColor === "var(--state-live)" ? undefined : liveColor}
              onClick={p.onOpenAgents}
            />
            <BigNumber
              value={pendingGates}
              label="待你处理"
              tone={pendingGates > 0 ? "var(--state-warn)" : undefined}
              onClick={() => p.onOpenInbox("")}
            />
            <BigNumber
              value={formatUsd(todaySpentCents(p.projects, p.nowSec))}
              label="今日花费"
              onClick={p.onOpenSpend}
            />
          </div>
        </div>
      </section>

      {available === 0 && connected > 0 ? (
        <a
          href="#/agents"
          className="-mt-4 flex items-center gap-3 rounded-2xl border border-surface-border bg-surface px-5 py-3.5 text-body text-foreground transition-colors duration-150 hover:bg-surface-hover"
        >
          <Dot color="var(--state-warn)" />
          <span className="min-w-0 flex-1">接入的智能体暂时都不可用，工厂停下了</span>
          <span className="inline-flex shrink-0 items-center gap-1 font-medium">
            去看看
            <ArrowRight className="h-4 w-4" />
          </span>
        </a>
      ) : null}

      <section aria-label="项目">
        <div className="mb-2 flex items-center gap-2 px-1 text-label">
          <span className="font-medium text-muted-foreground">项目</span>
          <span className="tabular-nums text-faint-foreground">{rows.length}</span>
        </div>
        {rows.length === 0 ? (
          <NoProjects inCluster={p.inCluster} />
        ) : (
          <div className="divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface">
            {shown.map((r) => (
              <ProjectRow
                key={r.proj.id}
                {...p}
                {...r}
                anyPending={rows.some((x) => x.pending > 0)}
              />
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
        )}
      </section>
    </div>
  );
}

/** "3 个需求，2 个已完成" when the work came from planner requests, else plain counts. */
function progressFact(row: Row): string {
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

function ProjectRow(p: OverviewViewProps & Row & { anyPending: boolean }) {
  const { proj, status } = p;
  const name = proj.name || proj.id;
  const progress = ticketProgress(p.tickets);
  const outcome = latestOutcome(proj.id, p.tickets, p.releases);
  // Why it is stuck leads when there is a why; the progress summary then moves to the third line.
  const progressText = progressFact(p);
  const reasons = status.reasons.join("，");
  const detail = [reasons ? progressText : "", outcome ? `最近：${outcome.text}` : ""]
    .filter(Boolean)
    .join(" · ");
  const over = proj.budget_cents > 0 && proj.spent_cents >= proj.budget_cents * 0.85;
  return (
    <div className="flex flex-col sm:flex-row sm:items-center">
      <button
        type="button"
        onClick={() => p.onOpenProject(proj.id)}
        className="flex min-w-0 flex-1 cursor-pointer flex-wrap items-center gap-x-4 gap-y-3 px-4 py-3.5 text-left transition-colors duration-150 hover:bg-surface-hover sm:px-5"
      >
        <div className="flex min-w-0 flex-1 basis-64 items-center gap-3.5">
          <ProjectInitial name={name} />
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
          <div
            className={cn(
              "w-full flex-col gap-1 sm:flex sm:w-36",
              progress.total > 0 ? "flex" : "hidden",
            )}
          >
            {progress.total > 0 ? (
              <>
                <div className="h-1 overflow-hidden rounded-full bg-[var(--seg-track)]">
                  <div
                    className="h-full rounded-full bg-[var(--state-live)]"
                    style={{ width: `${progress.pct}%` }}
                  />
                </div>
                <span className="text-caption tabular-nums text-muted-foreground">
                  完成 {progress.pct}% · {progress.done}/{progress.total}
                </span>
              </>
            ) : null}
          </div>
          <span
            title="已花 / 预算"
            className={cn(
              "shrink-0 text-right text-caption tabular-nums sm:w-28",
              over ? "text-[var(--state-warn)]" : "text-muted-foreground",
            )}
          >
            {formatUsd(proj.spent_cents)}
            {proj.budget_cents > 0 ? ` / ${formatUsd(proj.budget_cents)}` : ""}
          </span>
        </div>
      </button>
      {/* The slot stays when empty, so progress and spend line up down the list. */}
      <div className={cn("shrink-0 sm:flex sm:w-32 sm:justify-end", !p.anyPending && "sm:hidden")}>
        {p.pending > 0 ? (
          <button
            type="button"
            onClick={() => p.onOpenInbox(proj.id)}
            className="mb-3.5 ml-[62px] inline-flex shrink-0 cursor-pointer items-center justify-center gap-1 rounded-full bg-[var(--state-warn-soft)] px-3 py-1 text-label font-medium text-[var(--state-warn)] transition-opacity hover:opacity-80 sm:mx-0 sm:mr-5 sm:mb-0"
          >
            待你处理 {p.pending}
            <ChevronRight className="h-3.5 w-3.5" />
          </button>
        ) : null}
      </div>
    </div>
  );
}
