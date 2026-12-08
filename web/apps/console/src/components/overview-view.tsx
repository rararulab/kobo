import { NoProjects } from "@/components/no-projects";
import { Dot, ProjectList, type ProjectListData, projectRows } from "@/components/project-list";
import { factorySentence, todaySpentCents } from "@/lib/overview";
import { formatUsd } from "@kobo/sdk";
import { ArrowRight, Plus } from "lucide-react";
import type { ReactNode } from "react";

interface OverviewViewProps {
  data: ProjectListData;
  inCluster: boolean;
  /** Agent runs in flight right now. */
  activeRuns: number;
  onOpenAgents: () => void;
  onOpenSpend: () => void;
  onOpenComposer: () => void;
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
        className="text-[28px] leading-8 font-semibold tabular-nums text-foreground"
        style={tone ? { color: tone } : undefined}
      >
        {value}
      </span>
      <span className="text-caption text-muted-foreground">{label}</span>
    </button>
  );
}

/** The landing page: every project, how far along it is, and whether it needs the founder. */
export function OverviewView({ data, ...p }: OverviewViewProps) {
  const pendingGates = data.gates.filter((g) => g.status === "pending").length;
  const { enabled, connected, available } = data.agents;
  const rows = projectRows(data);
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
              agents: data.agents,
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
              onClick={() => data.onOpenInbox("")}
            />
            <BigNumber
              value={formatUsd(todaySpentCents(data.projects, data.nowSec))}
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
          {rows.length > 0 ? (
            <button
              type="button"
              onClick={p.onOpenComposer}
              className="ml-auto inline-flex cursor-pointer items-center gap-1 text-muted-foreground hover:text-foreground"
            >
              <Plus className="h-3.5 w-3.5" />
              新需求
            </button>
          ) : null}
        </div>
        {rows.length === 0 ? (
          <NoProjects inCluster={p.inCluster} />
        ) : (
          <ProjectList data={data} rows={rows} />
        )}
      </section>
    </div>
  );
}
