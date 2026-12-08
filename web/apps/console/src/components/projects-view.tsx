import { GateCard } from "@/components/gate-card";
import { StageIcon } from "@/components/status-glyphs";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Section } from "@/components/ui/section";
import { dailyCapCents, formatEventTime, latestRelease } from "@/lib/console";
import { cn } from "@/lib/utils";
import {
  type HumanGate,
  type KoboClient,
  type Project,
  type ReleaseReceipt,
  STAGE_LABELS,
  type Ticket,
  formatUsd,
  shortSha,
} from "@kobo/sdk";
import { ArrowLeft, ExternalLink } from "lucide-react";
import type { ReactNode } from "react";

const RECENT_TICKETS = 10;

const RELEASE_STATUS_LABEL: Record<string, string> = {
  queued: "排队中",
  released: "已发布",
  rejected: "已拒绝",
  rolled_back: "已回滚",
  rollback_failed: "回滚失败",
};

interface ProjectsViewProps {
  projects: Project[];
  tickets: Ticket[];
  gates: HumanGate[];
  releases: ReleaseReceipt[];
  /** Per project id: open (not live, cancelled or failed) issues, and all issues. */
  projectCounts: Record<string, { active: number; total: number }>;
  /** Project shown in detail; empty for the list. */
  projectId: string;
  client: KoboClient;
  onOpenProject: (id: string) => void;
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

function BudgetBar({ spent, budget }: { spent: number; budget: number }) {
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
  const project = p.projects.find((x) => x.id === p.projectId);
  if (p.projectId) {
    return project ? (
      <ProjectDetail {...p} project={project} />
    ) : (
      <div className="px-6 py-20 text-center text-label text-muted-foreground">
        没有项目 <span className="font-mono">{p.projectId}</span>。
      </div>
    );
  }
  return (
    <Section label="项目" count={p.projects.length}>
      {p.projects.map((proj) => {
        const counts = p.projectCounts[proj.id] ?? { active: 0, total: 0 };
        const release = latestRelease(p.releases, proj.id, false);
        return (
          <div key={proj.id} className="flex flex-wrap items-center gap-x-6 gap-y-2 px-4 py-3.5">
            <div className="flex min-w-0 flex-1 basis-56 flex-col gap-0.5">
              <button
                type="button"
                onClick={() => p.onOpenProject(proj.id)}
                className="flex cursor-pointer items-center gap-2 text-left text-body font-medium text-foreground hover:underline"
              >
                {proj.name || proj.id}
                <span className="font-mono text-caption font-normal text-faint-foreground">
                  {proj.id}
                </span>
                {proj.stack ? <Badge>{proj.stack}</Badge> : null}
              </button>
              <RepoLink slug={proj.repo_slug} />
            </div>
            <BudgetBar spent={proj.spent_cents} budget={proj.budget_cents} />
            <span className="w-20 text-caption tabular-nums text-muted-foreground">
              {capLabel(proj)}
            </span>
            <span className="w-28 text-caption tabular-nums text-muted-foreground">
              进行中 {counts.active}
              <span className="text-faint-foreground"> / 共 {counts.total}</span>
            </span>
            <span className="w-40 truncate text-caption text-muted-foreground">
              {release ? (
                <>
                  <span className="font-mono">{shortSha(release.candidate_sha)}</span>{" "}
                  {RELEASE_STATUS_LABEL[release.status] ?? release.status}
                  {release.created_at ? ` · ${formatEventTime(release.created_at)}` : ""}
                </>
              ) : (
                <span className="text-faint-foreground">还没有发布</span>
              )}
            </span>
          </div>
        );
      })}
    </Section>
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

function ProjectDetail(p: ProjectsViewProps & { project: Project }) {
  const proj = p.project;
  const recent = p.tickets
    .filter((t) => t.project_id === proj.id)
    .sort((a, b) => (b.updated_at ?? 0) - (a.updated_at ?? 0))
    .slice(0, RECENT_TICKETS);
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
        <RepoLink slug={proj.repo_slug} />
      </div>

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

      <Section label="最近工单" count={recent.length}>
        {recent.length === 0 ? (
          <div className="px-4 py-8 text-center text-label text-muted-foreground">还没有工单。</div>
        ) : (
          recent.map((t) => (
            <button
              key={t.id}
              type="button"
              onClick={() => p.onOpenTicket(t.id)}
              className="flex w-full cursor-pointer items-center gap-3 px-4 py-2.5 text-left transition-colors duration-150 hover:bg-surface-hover"
            >
              <StageIcon stage={t.stage} />
              <span className="min-w-0 flex-1 truncate text-body text-foreground">{t.title}</span>
              <span className="hidden shrink-0 text-caption text-muted-foreground sm:inline">
                {STAGE_LABELS[t.stage]}
              </span>
              <span className="shrink-0 font-mono text-caption text-faint-foreground">{t.id}</span>
            </button>
          ))
        )}
      </Section>
    </div>
  );
}
