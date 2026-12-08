import { AgentAvatar, KindPill, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { cn } from "@/lib/utils";
import {
  type Ticket,
  type UsageRecord,
  formatUsd,
  groupTicketsByStage,
  isShaPinned,
  matchesTicketId,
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
    if (u && matchesTicketId(u.run_id, ticketId)) return u;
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
        <h2 className="mb-1.5 text-body font-semibold text-foreground">No matching issues</h2>
        <p className="mx-auto max-w-[46ch] text-caption text-muted-foreground">
          Press <kbd className="rounded bg-muted px-1.5 py-0.5 font-mono text-micro">C</kbd> to
          create an issue or decompose a requirement.
        </p>
      </div>
    );
  }

  return (
    <div className="flex flex-col pb-10">
      {groups.map((g) => (
        <section key={g.stage} aria-label={`${g.label} issues`}>
          <div className="sticky top-0 z-10 flex h-9 items-center gap-2 border-b border-border bg-page-canvas/95 px-4 backdrop-blur-xs">
            <StageIcon stage={g.stage} />
            <span className="text-label font-medium text-foreground">{g.label}</span>
            <span className="font-mono text-caption tabular-nums text-faint-foreground">
              {g.tickets.length}
            </span>
          </div>

          <div className="divide-y divide-border/70">
            {g.tickets.map((t) => {
              const pinned = isShaPinned(t);
              const latestUsage = findLatestAgent(t.id, usage);

              return (
                <button
                  key={t.id}
                  type="button"
                  onClick={() => onSelectTicket(t.id)}
                  className={cn(
                    "grid h-[var(--issue-row-height)] w-full cursor-pointer grid-cols-[18px_18px_78px_minmax(0,1fr)_auto] items-center gap-3 px-4 text-left transition-colors duration-150 hover:bg-surface-hover/70",
                    selectedTicketId === t.id && "bg-surface-selected",
                  )}
                >
                  <PriorityBars priority={t.priority} />
                  <StageIcon stage={t.stage} />
                  <span className="font-mono text-caption text-muted-foreground">{t.id}</span>
                  <span className="truncate text-body font-medium text-foreground">{t.title}</span>

                  <div className="flex items-center gap-3">
                    <KindPill kind={t.kind} />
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
                    <span className="hidden w-24 text-right font-mono text-caption tabular-nums text-faint-foreground md:inline">
                      {formatUsd(t.spent_cents)}/{formatUsd(t.budget_cents)}
                    </span>
                    <span
                      className={cn(
                        "inline-flex w-[74px] items-center justify-end gap-1 font-mono text-caption",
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
