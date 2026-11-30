import { AgentAvatar, KindPill, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { cn } from "@/lib/utils";
import {
  BOARD_COLUMNS,
  type ParsedRunRecord,
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  isShaPinned,
  shortSha,
} from "@kobo/sdk";
import { Check, GitCommitHorizontal, RotateCw } from "lucide-react";

interface BoardViewProps {
  tickets: Ticket[];
  usage: UsageRecord[];
  runs: ParsedRunRecord[];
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

export function BoardView({
  tickets,
  usage,
  runs,
  selectedTicketId,
  onSelectTicket,
}: BoardViewProps) {
  const runCountByTicket = new Map<string, number>();
  for (const r of runs) {
    if (r.ticket_id) {
      runCountByTicket.set(r.ticket_id, (runCountByTicket.get(r.ticket_id) ?? 0) + 1);
    }
  }

  return (
    <div className="flex h-full gap-3 overflow-x-auto p-4">
      {BOARD_COLUMNS.map((col) => {
        const colTickets = tickets
          .filter((t) => col.stages.includes(t.stage))
          .sort((a, b) => a.priority - b.priority);

        const representativeStage = col.stages[0] ?? "intake";

        return (
          <section
            key={col.id}
            aria-label={`${col.label} column`}
            className="flex w-[292px] shrink-0 flex-col rounded-xl border border-surface-border/70 bg-board-column"
          >
            <header className="flex items-center justify-between px-3 py-2.5">
              <div className="flex items-center gap-2">
                <StageIcon stage={representativeStage} />
                <h2 className="text-[12.5px] font-semibold text-foreground">{col.label}</h2>
              </div>
              <span className="rounded-md bg-surface px-1.5 py-0.5 font-mono text-[11px] tabular-nums text-muted-foreground">
                {colTickets.length}
              </span>
            </header>

            <div className="flex flex-1 flex-col gap-2 overflow-y-auto px-2 pb-2.5">
              {colTickets.length === 0 ? (
                <div className="rounded-lg border border-dashed border-surface-border/60 px-3 py-6 text-center text-[11.5px] text-faint-foreground">
                  No issues
                </div>
              ) : (
                colTickets.map((t) => {
                  const pinned = isShaPinned(t);
                  const latestUsage = findLatestAgent(t.id, usage);
                  const runCount = runCountByTicket.get(t.id) ?? 0;
                  const showSubStage = col.stages.length > 1;

                  return (
                    <button
                      key={t.id}
                      type="button"
                      onClick={() => onSelectTicket(t.id)}
                      className={cn(
                        "group flex w-full cursor-pointer flex-col gap-2 rounded-lg border bg-board-card p-3 text-left transition-all",
                        "hover:border-primary/45 hover:bg-board-card-hover",
                        selectedTicketId === t.id
                          ? "border-primary bg-surface-selected shadow-xs"
                          : "border-surface-border/80",
                      )}
                    >
                      <div className="flex items-center justify-between gap-2">
                        <div className="flex items-center gap-1.5">
                          <PriorityBars priority={t.priority} />
                          <span className="font-mono text-[11px] font-medium text-muted-foreground">
                            {t.id}
                          </span>
                        </div>
                        <KindPill kind={t.kind} />
                      </div>

                      <div className="line-clamp-2 text-[13px] font-medium leading-snug text-foreground">
                        {t.title}
                      </div>

                      {showSubStage ? (
                        <div className="flex items-center gap-1.5 text-[11px] text-muted-foreground">
                          <StageIcon stage={t.stage} className="h-3 w-3" />
                          <span>{STAGE_LABELS[t.stage]}</span>
                          {runCount > 0 ? (
                            <span className="ml-auto font-mono text-[10.5px] text-faint-foreground">
                              {runCount} {runCount === 1 ? "run" : "runs"}
                            </span>
                          ) : null}
                        </div>
                      ) : null}

                      <div className="mt-0.5 flex items-center justify-between gap-2 border-t border-surface-border/50 pt-2">
                        <div className="flex min-w-0 items-center gap-1.5">
                          {latestUsage ? (
                            <>
                              <AgentAvatar
                                name={latestUsage.profile_id}
                                kind={latestUsage.agent_kind}
                                size="xs"
                              />
                              <span className="truncate font-mono text-[10.5px] text-muted-foreground">
                                {latestUsage.profile_id}
                              </span>
                            </>
                          ) : (
                            <span className="font-mono text-[10.5px] text-faint-foreground">
                              {t.project_id}
                            </span>
                          )}
                        </div>

                        <div className="flex shrink-0 items-center gap-1.5">
                          {t.verify_retries > 0 ? (
                            <span
                              title={`${t.verify_retries} verify retries`}
                              className="inline-flex items-center gap-0.5 font-mono text-[10.5px] text-[var(--state-warn)]"
                            >
                              <RotateCw className="h-2.5 w-2.5" />
                              {t.verify_retries}
                            </span>
                          ) : null}
                          {t.candidate_sha ? (
                            <span
                              className={cn(
                                "inline-flex items-center gap-1 rounded px-1.5 py-[1px] font-mono text-[10px]",
                                pinned
                                  ? "bg-[var(--state-live-soft)] text-[var(--state-live)]"
                                  : "bg-surface-raised text-muted-foreground",
                              )}
                            >
                              {pinned ? (
                                <Check className="h-2.5 w-2.5" />
                              ) : (
                                <GitCommitHorizontal className="h-2.5 w-2.5" />
                              )}
                              {shortSha(t.candidate_sha)}
                            </span>
                          ) : null}
                        </div>
                      </div>
                    </button>
                  );
                })
              )}
            </div>
          </section>
        );
      })}
    </div>
  );
}
