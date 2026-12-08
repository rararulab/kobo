import { GateCard } from "@/components/gate-card";
import { NoProjects } from "@/components/no-projects";
import { ProjectDescription } from "@/components/project-description";
import { ProjectList, type ProjectListData, projectRows } from "@/components/project-list";
import {
  ProgressBar,
  RequirementRow,
  StageCounts,
  TicketsByStage,
} from "@/components/project-progress";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Section } from "@/components/ui/section";
import { dailyCapCents, formatEventTime, latestRelease } from "@/lib/console";
import {
  mergeIntakeJobs,
  projectRequirements,
  requirementCounts,
  ticketProgress,
  unlinkedTickets,
} from "@/lib/overview";
import { cn } from "@/lib/utils";
import {
  type IntakeJob,
  type KoboClient,
  type Project,
  type RequirementCounts,
  formatUsd,
} from "@kobo/sdk";
import { ArrowLeft, ExternalLink } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";

interface ProjectsViewProps {
  /** `intakeJobs` has only the newest requests; the detail page fetches its project's rest. */
  data: ProjectListData;
  inCluster: boolean;
  /** Project shown in detail; empty for the list. */
  projectId: string;
  client: KoboClient;
  onOpenTicket: (id: string) => void;
  onResolved: (msg: string) => void;
}

function RepoLink({ slug }: { slug?: string }) {
  if (!slug) return <span className="text-faint-foreground">—</span>;
  return (
    <a
      href={`https://github.com/${slug}`}
      target="_blank"
      rel="noreferrer"
      className="inline-flex min-w-0 items-center gap-1 font-mono text-caption text-[var(--brand)] hover:underline"
    >
      <span className="truncate">{slug}</span>
      <ExternalLink className="h-3 w-3 shrink-0" />
    </a>
  );
}

export function BudgetBar({ spent, budget }: { spent: number; budget: number }) {
  const pct = budget > 0 ? Math.min(100, (spent / budget) * 100) : 0;
  return (
    <div className="flex items-center gap-2">
      <div className="h-1.5 w-24 overflow-hidden rounded-full bg-surface-border">
        <div
          className={cn("h-full rounded-full", pct > 85 ? "bg-[var(--state-warn)]" : "bg-primary")}
          style={{ width: `${Math.max(2, pct)}%` }}
        />
      </div>
      <span className="font-mono text-caption tabular-nums text-muted-foreground">
        {formatUsd(spent)} / {formatUsd(budget)}
      </span>
    </div>
  );
}

const capLabel = (p: Project) => {
  const cap = dailyCapCents(p);
  return cap === null ? "不限" : `${formatUsd(cap)}/天`;
};

export function ProjectsView(p: ProjectsViewProps) {
  const project = p.data.projects.find((x) => x.id === p.projectId);
  if (p.projectId) {
    return project ? (
      <ProjectDetail key={project.id} {...p} {...p.data} project={project} />
    ) : (
      <div className="px-6 py-20 text-center text-label text-muted-foreground">
        没有项目 <span className="font-mono">{p.projectId}</span>。
      </div>
    );
  }
  if (p.data.projects.length === 0) return <NoProjects inCluster={p.inCluster} />;
  return (
    <section aria-label="项目">
      <div className="mb-2 flex items-center gap-2 px-1 text-label">
        <span className="font-medium text-muted-foreground">项目</span>
        <span className="tabular-nums text-faint-foreground">{p.data.projects.length}</span>
      </div>
      <ProjectList data={p.data} rows={projectRows(p.data)} />
    </section>
  );
}

function Row({ label, children }: { label: string; children: ReactNode }) {
  return (
    <>
      <dt className="text-muted-foreground">{label}</dt>
      <dd className="min-w-0 text-foreground [overflow-wrap:anywhere]">{children}</dd>
    </>
  );
}

/** All of the project's requests: fetched when the page opens and whenever their counts change. */
function useProjectIntake(
  client: KoboClient,
  projectId: string,
  recent: IntakeJob[],
  counts: RequirementCounts,
) {
  const [full, setFull] = useState<IntakeJob[]>([]);
  const [settled, setSettled] = useState(false);
  const version = `${counts.total}/${counts.done}/${counts.planning}`;
  // biome-ignore lint/correctness/useExhaustiveDependencies: `version` is the refetch trigger
  useEffect(() => {
    let live = true;
    client
      .fetchProjectIntake(projectId)
      .then((jobs) => live && setFull(jobs))
      .catch(() => {}) // the newest requests still show, and the section says it is partial
      .finally(() => live && setSettled(true));
    return () => {
      live = false;
    };
  }, [client, projectId, version]);
  return { jobs: mergeIntakeJobs(full, recent), settled };
}

function ProjectDetail(p: ProjectsViewProps & ProjectListData & { project: Project }) {
  const proj = p.project;
  const own = p.tickets.filter((t) => t.project_id === proj.id);
  const progress = ticketProgress(own);
  const counts = requirementCounts(p.requirements, p.intakeJobs, own, proj.id);
  const { jobs, settled } = useProjectIntake(p.client, proj.id, p.intakeJobs, counts);
  const reqs = projectRequirements(jobs, own, proj.id);
  const partial = settled && reqs.length < counts.total;
  const others = unlinkedTickets(own, reqs);
  const paper = latestRelease(p.releases, proj.id, true);
  const promoteGates = p.gates.filter(
    (g) => g.project_id === proj.id && g.category === "promote_live" && g.status === "pending",
  );
  const isVenture = proj.id !== "META";
  const softBudget = proj.blueprint?.soft_budget ?? false;

  return (
    <div className="flex flex-col gap-8">
      <div className="flex flex-col gap-1.5">
        <div>
          <Button variant="ghost" size="sm" onClick={() => p.onOpenProject("")}>
            <ArrowLeft className="h-3.5 w-3.5" />
            项目
          </Button>
        </div>
        <h1 className="flex flex-wrap items-center gap-2 text-title font-semibold">
          {proj.name || proj.id}
          <span className="font-mono text-caption font-normal text-faint-foreground">
            {proj.id}
          </span>
          {proj.stack ? <Badge>{proj.stack}</Badge> : null}
        </h1>
        <ProjectDescription project={proj} client={p.client} onSaved={p.onResolved} />
        {proj.repo_slug ? <RepoLink slug={proj.repo_slug} /> : null}
        <div className="mt-3 flex max-w-xl flex-col gap-1.5">
          <ProgressBar progress={progress} />
          <StageCounts progress={progress} />
        </div>
      </div>

      {reqs.length > 0 ? (
        <Section
          label="需求"
          count={Math.max(reqs.length, counts.total)}
          aside={`${counts.done} 个已完成${partial ? ` · 只列出最近 ${reqs.length} 个` : ""}`}
        >
          {reqs.map((r) => (
            <RequirementRow
              key={r.job.id}
              req={r}
              onOpenTicket={p.onOpenTicket}
              defaultOpen={r.state !== "done"}
            />
          ))}
        </Section>
      ) : null}

      <Section label={reqs.length > 0 ? "其他工单" : "工单"} count={others.length}>
        {others.length === 0 ? (
          <div className="px-4 py-8 text-center text-label text-muted-foreground">
            {own.length === 0 ? "还没有工单。" : "所有工单都归在上面的需求里。"}
          </div>
        ) : (
          <div className="px-2 py-2">
            <TicketsByStage tickets={others} onOpenTicket={p.onOpenTicket} />
          </div>
        )}
      </Section>

      {isVenture ? (
        <Section label="模拟盘 / 实盘">
          <div className="px-4 py-3.5 text-label">
            {paper ? (
              <span>
                模拟盘运行 <span className="font-mono text-foreground">{paper.candidate_sha}</span>
                {paper.created_at ? `，始于 ${formatEventTime(paper.created_at)}` : ""}。稳定运行{" "}
                {proj.promote_after_days ?? 3} 天且无 P0/P1 事故后，会请你决定是否上线实盘。
              </span>
            ) : (
              <span className="text-muted-foreground">还没有模拟盘版本。</span>
            )}
          </div>
          {promoteGates.map((g) => (
            <GateCard
              key={g.id}
              gate={g}
              projectName={proj.name || proj.id}
              client={p.client}
              onResolved={p.onResolved}
            />
          ))}
        </Section>
      ) : null}

      <Section label="设置" aside="只读">
        <dl className="grid grid-cols-[120px_1fr] gap-x-4 gap-y-2.5 px-4 py-3.5 text-label">
          <Row label="验证命令">
            <code className="font-mono text-caption">{proj.verify_cmd || "—"}</code>
          </Row>
          <Row label="预算">
            <BudgetBar spent={proj.spent_cents} budget={proj.budget_cents} />
          </Row>
          <Row label="超预算时">{softBudget ? "只提醒，继续运行" : "暂停，等你决定"}</Row>
          <Row label="每日上限">{capLabel(proj)}</Row>
          <Row label="自动合并发布">{(proj.auto_merge_releases ?? true) ? "是" : "否"}</Row>
          {isVenture ? <Row label="上线前模拟">{proj.promote_after_days ?? 3} 天</Row> : null}
        </dl>
      </Section>
    </div>
  );
}
