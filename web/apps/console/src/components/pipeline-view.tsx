import { AgentAvatar, KindPill, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { cn } from "@/lib/utils";
import {
  type Ticket,
  type UsageRecord,
  groupTicketsByStage,
  isShaPinned,
  shortSha,
} from "@kobo/sdk";
import { Check, GitCommitHorizontal } from "lucide-react";

interface PipelineViewProps {
  tickets: Ticket[];
  usage: UsageRecord[];
  selectedTicketId: string;
  onSelectTicket: (id: string) => void;
}

function findLatestAgent(ticketId: string, usage: UsageRecord[]): UsageRecord | null {
  for (let i = usage.length - 1; i >= 0; i--) {
    const u = usage[i];
    if (u?.run_id.includes(ticketId)) return u;
  }
  return null;
}

export function PipelineView({
  tickets,
  usage,
  selectedTicketId,
  onSelectTicket,
}: PipelineViewProps) {
  const groups = groupTicketsByStage(tickets);

  if (groups.length === 0) {
    return (
      <div className="px-6 py-20 text-center">
        <h2 className="mb-1.5 text-sm font-semibold">No matching issues</h2>
        <p className="mx-auto max-w-[46ch] text-xs text-muted-foreground">
          Press{" "}
          <kbd className="rounded border border-surface-border px-1.5 py-0.5 font-mono">C</kbd> to
          create a ticket or submit a requirement for autonomous decomposition.
        </p>
      </div>
    );
  }

  return (
    <div className="flex flex-col pb-8">
      {groups.map((g) => (
        <section key={g.stage} aria-label={`${g.label} issues`}>
          <div className="sticky top-0 z-10 flex items-center gap-2 border-y border-surface-border/70 bg-surface/80 px-4 py-2 backdrop-blur-xs">
            <StageIcon stage={g.stage} />
            <span className="text-[12px] font-semibold text-foreground">{g.label}</span>
            <span className="rounded bg-surface-raised px-1.5 py-[1px] font-mono text-[10.5px] tabular-nums text-muted-foreground">
              {g.tickets.length}
            </span>
          </div>

          <div className="divide-y divide-surface-border/50">
            {g.tickets.map((t) => {
              const pinned = isShaPinned(t);
              const latestUsage = findLatestAgent(t.id, usage);

              return (
                <button
                  key={t.id}
                  type="button"
                  onClick={() => onSelectTicket(t.id)}
                  className={cn(
                    "grid w-full cursor-pointer grid-cols-[20px_18px_82px_minmax(0,1fr)_auto] items-center gap-3 px-4 py-2.5 text-left transition-colors hover:bg-surface-hover",
                    selectedTicketId === t.id && "bg-surface-selected",
                  )}
                >
                  <PriorityBars priority={t.priority} />
                  <StageIcon stage={t.stage} />
                  <span className="font-mono text-[11.5px] text-muted-foreground">{t.id}</span>
                  <span className="truncate text-[13px] font-medium text-foreground">
                    {t.title}
                  </span>

                  <div className="flex items-center gap-2.5">
                    <KindPill kind={t.kind} />
                    {latestUsage ? (
                      <div className="hidden items-center gap-1.5 sm:flex">
                        <AgentAvatar
                          name={latestUsage.profile_id}
                          kind={latestUsage.agent_kind}
                          size="xs"
                        />
                        <span className="max-w-[96px] truncate font-mono text-[11px] text-muted-foreground">
                          {latestUsage.profile_id}
                        </span>
                      </div>
                    ) : null}
                    <span className="hidden w-16 text-right font-mono text-[11px] tabular-nums text-faint-foreground md:inline">
                      {t.spent_cents}/{t.budget_cents}c
                    </span>
                    <span
                      className={cn(
                        "inline-flex w-[76px] items-center justify-end gap-1 font-mono text-[11px]",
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
              );
            })}
          </div>
        </section>
      ))}
    </div>
  );
}
