import { ActivityLog } from "@/components/activity-log";
import { NoProjects } from "@/components/no-projects";
import { StageCounts, TicketLine } from "@/components/project-progress";
import { Button } from "@/components/ui/button";
import { Section } from "@/components/ui/section";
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
  type ActiveRunRecord,
  type HumanGate,
  type IntakeJob,
  type LedgerEvent,
  type Project,
  type ReleaseReceipt,
  type RequirementCounts,
  type Ticket,
  formatUsd,
} from "@kobo/sdk";
import { ChevronDown } from "lucide-react";
import { useState } from "react";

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
  activeRuns: ActiveRunRecord[];
  /** The newest ledger events, oldest first. */
  events: LedgerEvent[];
  nowSec: number;
  onOpenProject: (id: string) => void;
  onOpenTicket: (id: string) => void;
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

function Fact({
  label,
  value,
  tone,
  onClick,
}: {
  label: string;
  value: string;
  tone?: string;
  onClick: () => void;
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      className="cursor-pointer text-body text-muted-foreground transition-colors duration-150 hover:text-foreground"
    >
      {label}
      <span
        className="ml-2 font-semibold text-foreground"
        style={tone ? { color: tone } : undefined}
      >
        {value}
      </span>
    </button>
  );
}

/** The oldest thing only the founder can settle: the one solid block on the page. */
function DecisionCard({
  gate,
  project,
  more,
  onOpen,
}: {
  gate: HumanGate;
  project: string;
  more: number;
  onOpen: () => void;
}) {
  return (
    <section
      aria-label="等你决定"
      className="flex flex-col items-start gap-3 rounded-2xl bg-[var(--signal)] p-5 text-[var(--signal-foreground)]"
    >
      <h2 className="text-body font-semibold">{project} 等你决定</h2>
      <p className="line-clamp-6 whitespace-pre-line text-title-sm [overflow-wrap:anywhere]">
        {gate.prompt.replace(/[#*`>]/g, "").trim()}
      </p>
      <div className="mt-1 flex items-center gap-3">
        <button
          type="button"
          onClick={onOpen}
          className="h-9 cursor-pointer rounded-lg bg-[var(--signal-foreground)] px-4 text-label font-semibold text-white transition-transform duration-150 focus-visible:outline-[var(--signal-foreground)] pointer-coarse:h-11 active:scale-[0.97]"
        >
          去决定
        </button>
        {more > 0 ? <span className="text-label">还有 {more} 件</span> : null}
      </div>
    </section>
  );
}

interface Row {
  proj: Project;
  tickets: Ticket[];
  status: ProjectStatusResult;
  reqs: RequirementCounts;
}

/** The landing page: every project, how far along it is, and whether it needs the founder. */
export function OverviewView(p: OverviewViewProps) {
  const [showAll, setShowAll] = useState(false);
  const pending = p.gates.filter((g) => g.status === "pending");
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
      return { proj, tickets, status, reqs };
    })
    .sort((a, b) => STATUS_RANK[a.status.status] - STATUS_RANK[b.status.status]);
  const shown = showAll ? rows : rows.slice(0, COLLAPSE_AFTER);
  const agentTone =
    enabled === 0 || available === 0
      ? "var(--state-danger)"
      : available < enabled
        ? "var(--state-warn)"
        : undefined;

  const [gate] = pending;
  const gateProject = p.projects.find((x) => x.id === gate?.project_id);
  const recent = p.events.slice().reverse();

  return (
    <div className="flex flex-col gap-8 pt-8 sm:pt-12">
      <header>
        <h1 className="text-title-lg font-semibold text-foreground sm:text-figure sm:leading-[1.45]">
          {/* Lines break between clauses, never inside a word. */}
          {factorySentence({
            statuses: rows.map((r) => r.status.status),
            pendingGates: pending.length,
            activeRuns: p.activeRuns.length,
            agents: p.agents,
          })
            .split(/(?<=，)/)
            .map((clause) => (
              <span key={clause} className="inline-block">
                {clause}
              </span>
            ))}
        </h1>
        <div className="mt-4 flex flex-wrap items-center gap-x-8 gap-y-2">
          <Fact
            label="可用智能体"
            value={`${available}/${enabled}`}
            tone={agentTone}
            onClick={p.onOpenAgents}
          />
          <Fact
            label="今日花费"
            value={formatUsd(todaySpentCents(p.projects, p.nowSec))}
            onClick={p.onOpenSpend}
          />
          {available === 0 ? (
            <Button onClick={p.onOpenAgents}>
              {connected === 0 ? "接入智能体" : "查看智能体"}
            </Button>
          ) : null}
        </div>
      </header>

      <div className="grid items-start gap-8 lg:grid-cols-[minmax(0,1fr)_344px] lg:gap-6">
        {/* On a phone the decision comes before the projects. */}
        <div className="contents lg:order-2 lg:flex lg:flex-col lg:gap-6">
          {gate ? (
            <DecisionCard
              gate={gate}
              project={gateProject?.name || gate.project_id}
              more={pending.length - 1}
              onOpen={() => p.onOpenInbox(gate.project_id)}
            />
          ) : null}
          {recent.length + p.activeRuns.length > 0 ? (
            <div className="order-last min-w-0">
              <Section label="最近动态">
                <ActivityLog
                  events={recent}
                  activeRuns={p.activeRuns}
                  tickets={p.tickets}
                  onOpenTicket={p.onOpenTicket}
                  limit={6}
                />
              </Section>
            </div>
          ) : null}
        </div>

        {rows.length === 0 ? (
          <NoProjects inCluster={p.inCluster} />
        ) : (
          <Section label="项目" count={rows.length}>
            {shown.map((r) => (
              <ProjectRow key={r.proj.id} {...p} {...r} />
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
          </Section>
        )}
      </div>
    </div>
  );
}

function ProjectRow(p: OverviewViewProps & Row) {
  const { proj, status } = p;
  const progress = ticketProgress(p.tickets);
  const outcome = latestOutcome(proj.id, p.tickets, p.releases);
  const reasons = status.reasons.join("，");
  const over = proj.budget_cents > 0 && proj.spent_cents >= proj.budget_cents * 0.85;
  return (
    <button
      type="button"
      onClick={() => p.onOpenProject(proj.id)}
      className="flex w-full cursor-pointer flex-col px-5 py-5 text-left transition-colors duration-150 hover:bg-surface-hover"
    >
      <span className="flex w-full items-baseline gap-3">
        <span className="shrink-0 text-title-lg font-semibold text-foreground">
          {proj.name || proj.id}
        </span>
        <span className="min-w-0 flex-1 truncate text-label text-muted-foreground">
          {proj.description}
        </span>
        <span className="inline-flex shrink-0 items-center gap-2 text-label text-foreground">
          <Dot color={STATUS_DOT[status.status]} className="h-2 w-2" />
          {PROJECT_STATUS_LABEL[status.status]}
        </span>
      </span>
      <TicketLine progress={progress} className="my-4 h-3 w-full" />
      <span className="flex w-full flex-wrap justify-between gap-x-4 text-label text-muted-foreground">
        {progress.total > 0 ? <StageCounts progress={progress} /> : <span>还没有任务</span>}
        <span title="已花 / 预算" className={over ? "text-[var(--state-warn)]" : undefined}>
          {formatUsd(proj.spent_cents)}
          {proj.budget_cents > 0 ? ` / ${formatUsd(proj.budget_cents)}` : ""}
        </span>
      </span>
      {p.reqs.total > 0 ? (
        <span className="mt-1.5 text-label text-muted-foreground">
          {p.reqs.total} 个需求，{p.reqs.done} 个已完成
        </span>
      ) : null}
      {reasons ? (
        <span
          className={cn(
            "mt-1.5 text-label",
            status.status === "blocked" ? "text-[var(--state-danger)]" : "text-muted-foreground",
          )}
        >
          {reasons}
        </span>
      ) : null}
      {outcome ? (
        <span
          className={cn(
            "mt-1.5 w-full truncate text-label",
            outcome.tone === "danger" ? "text-[var(--state-danger)]" : "text-muted-foreground",
          )}
        >
          最近：{outcome.text}
        </span>
      ) : null}
    </button>
  );
}
