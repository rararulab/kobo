import { PrChip } from "@/components/delivery-card";
import {
  AgentAvatar,
  KindPill,
  PriorityBars,
  StageIcon,
  TicketFlags,
} from "@/components/status-glyphs";
import { needsAttention, plainTitle } from "@/lib/console";
import { plainMessage, ticketRef } from "@/lib/plain-text";
import { cn } from "@/lib/utils";
import {
  type Project,
  type Ticket,
  type UsageRecord,
  formatUsd,
  groupTicketsByStage,
  isShaPinned,
  matchesTicketId,
  shortSha,
} from "@kobo/sdk";
import { Check, ChevronDown, GitCommitHorizontal } from "lucide-react";
import { useState } from "react";

/** Rows shown per stage before "Show N more" (Live alone grows without bound). */
const COLLAPSED_ROWS = 6;

interface PipelineViewProps {
  tickets: Ticket[];
  projects: Project[];
  usage: UsageRecord[];
  selectedTicketId: string;
  onSelectTicket: (id: string) => void;
}

function findLatestAgent(ticketId: string, usage: UsageRecord[]): UsageRecord | null {
  for (let i = usage.length - 1; i >= 0; i--) {
    const u = usage[i];
    if (u && matchesTicketId(u.run_id, ticketId)) return u;
  }
  return null;
}

export function PipelineView({
  tickets,
  projects,
  usage,
  selectedTicketId,
  onSelectTicket,
}: PipelineViewProps) {
  const groups = groupTicketsByStage(tickets);
  const [expanded, setExpanded] = useState<Record<string, boolean>>({});
  const nowSec = Date.now() / 1000;
  const attention = tickets.filter((t) => needsAttention(t, nowSec));

  function renderRow(t: Ticket) {
    const over = t.budget_cents > 0 && t.spent_cents > t.budget_cents;
    const pinned = isShaPinned(t);
    const latestUsage = findLatestAgent(t.id, usage);
    const project = projects.find((p) => p.id === t.project_id);

    // The PR link sits beside the row button, not inside it: no link nested in a button.
    return (
      <div
        key={t.id}
        className={cn(
          "flex items-center transition-colors duration-150 hover:bg-surface-hover",
          selectedTicketId === t.id && "bg-surface-selected",
        )}
      >
        <button
          type="button"
          onClick={() => onSelectTicket(t.id)}
          className="grid min-w-0 flex-1 cursor-pointer grid-cols-[18px_minmax(0,1fr)_auto] items-center gap-3 px-4 py-3 text-left"
        >
          <StageIcon stage={t.stage} />
          <span className="min-w-0">
            <span className="flex min-w-0 items-center gap-1.5">
              <span className="truncate text-body text-foreground">{plainTitle(t.title)}</span>
              <TicketFlags ticket={t} project={project} />
            </span>
            <span className="mt-0.5 flex items-center gap-1.5 text-caption text-muted-foreground">
              <PriorityBars priority={t.priority} />
              <span className="shrink-0 text-faint-foreground">{ticketRef(t)}</span>
              {t.next_step ? (
                <span className="truncate" title={t.next_step}>
                  · {plainMessage(t.next_step)}
                </span>
              ) : null}
              {over ? (
                <span className="shrink-0 text-[var(--state-warn)]">
                  · {formatUsd(t.spent_cents)} / {formatUsd(t.budget_cents)}
                </span>
              ) : null}
            </span>
          </span>

          <div className="flex items-center gap-3">
            <span className="hidden sm:inline-flex">
              <KindPill kind={t.kind} />
            </span>
            {latestUsage ? (
              <div className="hidden items-center gap-1.5 sm:flex">
                <AgentAvatar
                  name={latestUsage.profile_id}
                  kind={latestUsage.agent_kind}
                  size="xs"
                />
                <span className="max-w-[96px] truncate text-caption text-muted-foreground">
                  {latestUsage.profile_id}
                </span>
              </div>
            ) : null}
            <span
              className={cn(
                "hidden w-[74px] items-center justify-end gap-1 font-mono text-caption sm:inline-flex",
                pinned ? "text-[var(--state-live)]" : "text-faint-foreground",
              )}
            >
              {t.candidate_sha ? (
                pinned ? (
                  <Check className="h-3 w-3 shrink-0" />
                ) : (
                  <GitCommitHorizontal className="h-3 w-3 shrink-0" />
                )
              ) : null}
              {shortSha(t.candidate_sha)}
            </span>
          </div>
        </button>
        <PrChip ticket={t} slug={project?.repo_slug} className="pr-4" />
      </div>
    );
  }

  if (groups.length === 0) {
    return (
      <div className="px-6 py-20 text-center">
        <h2 className="mb-1.5 text-body font-semibold text-foreground">没有匹配的工单</h2>
        <p className="mx-auto max-w-[46ch] text-caption text-muted-foreground">
          按 <kbd className="rounded bg-muted px-1.5 py-0.5 font-mono text-micro">C</kbd>{" "}
          新建工单，或让 Kobo 拆解需求。
        </p>
      </div>
    );
  }

  return (
    <div className="flex flex-col gap-6">
      {attention.length > 0 ? (
        <section aria-label="需要关注的工单">
          <div className="mb-2 flex items-center gap-2 px-1">
            <span className="text-caption font-semibold uppercase tracking-[0.08em] text-[var(--state-danger)]">
              需要关注
            </span>
            <span className="text-caption tabular-nums text-faint-foreground">
              {attention.length}
            </span>
            <span className="ml-auto hidden text-caption text-muted-foreground sm:inline">
              等你处理、失败、超支或 6 小时没有进展
            </span>
          </div>
          <div className="divide-y divide-border overflow-hidden rounded-2xl border border-[var(--state-danger)]/30 bg-surface shadow-[var(--surface-shadow)]">
            {attention.map(renderRow)}
          </div>
        </section>
      ) : null}
      {groups.map((g) => (
        <section key={g.stage} aria-label={`${g.label}的工单`}>
          <div className="mb-2 flex items-center gap-2 px-1">
            <span className="text-caption font-semibold uppercase tracking-[0.08em] text-muted-foreground">
              {g.label}
            </span>
            <span className="text-caption tabular-nums text-faint-foreground">
              {g.tickets.length}
            </span>
          </div>

          <div className="divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)]">
            {(expanded[g.stage] ? g.tickets : g.tickets.slice(0, COLLAPSED_ROWS)).map(renderRow)}
            {g.tickets.length > COLLAPSED_ROWS ? (
              <button
                type="button"
                onClick={() => setExpanded((e) => ({ ...e, [g.stage]: !e[g.stage] }))}
                className="flex w-full cursor-pointer items-center justify-center gap-1 py-2.5 text-label text-muted-foreground hover:text-foreground"
              >
                {expanded[g.stage] ? "收起" : `再显示 ${g.tickets.length - COLLAPSED_ROWS} 个`}
                <ChevronDown
                  className={cn(
                    "h-3.5 w-3.5 transition-transform",
                    expanded[g.stage] && "rotate-180",
                  )}
                />
              </button>
            ) : null}
          </div>
        </section>
      ))}
    </div>
  );
}
