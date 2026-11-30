import { AgentAvatar, KindPill, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { cn } from "@/lib/utils";
import {
  BOARD_COLUMNS,
  type ParsedRunRecord,
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  isShaPinned,
  matchesTicketId,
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
    if (u && matchesTicketId(u.run_id, ticketId)) return u;
  }
  return null;
}

const ACTIVE_STAGES = new Set([
  "implementing",
  "verifying",
  "reviewing",
  "holdout_testing",
  "releasing",
]);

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
    <div className="scrollbar-slim flex h-full gap-3 overflow-x-auto p-4">
      {BOARD_COLUMNS.map((col) => {
        const colTickets = tickets
          .filter((t) => col.stages.includes(t.stage))
          .sort((a, b) => a.priority - b.priority);

        const representativeStage = col.stages[0] ?? "intake";

        return (
          <section
            key={col.id}
            aria-label={`${col.label} column`}
            className="flex w-[296px] shrink-0 flex-col rounded-xl bg-board-column p-2"
          >
            <header className="flex items-center justify-between px-1.5 pb-2 pt-1">
              <div className="flex items-center gap-2">
                <StageIcon stage={representativeStage} />
                <h2 className="text-label font-medium text-foreground">{col.label}</h2>
                <span className="font-mono text-caption tabular-nums text-faint-foreground">
                  {colTickets.length}
                </span>
              </div>
            </header>

            <div className="scrollbar-slim flex flex-1 flex-col gap-2 overflow-y-auto">
              {colTickets.length === 0 ? (
                <div className="px-2 py-8 text-center text-caption text-faint-foreground">
                  No issues
                </div>
              ) : (
                colTickets.map((t) => {
                  const pinned = isShaPinned(t);
                  const latestUsage = findLatestAgent(t.id, usage);
                  const runCount = runCountByTicket.get(t.id) ?? 0;
                  const showSubStage = col.stages.length > 1;
                  const isRunning = ACTIVE_STAGES.has(t.stage);

                  return (
                    <button
                      key={t.id}
                      type="button"
                      onClick={() => onSelectTicket(t.id)}
                      className={cn(
                        "group flex w-full cursor-pointer flex-col rounded-lg border-[0.5px] bg-board-card px-3 py-2.5 text-left shadow-[var(--surface-shadow)]",
                        "transition-[background-color,border-color,transform] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] active:scale-[0.99]",
                        selectedTicketId === t.id
                          ? "border-brand/60 bg-surface-selected"
                          : "border-board-card-border hover:border-foreground/15 hover:bg-board-card-hover",
                      )}
                    >
                      {/* Row 1: Priority + Identifier + Live Activity */}
                      <div className="flex items-center justify-between gap-2">
                        <div className="flex min-w-0 items-center gap-1.5">
                          <PriorityBars priority={t.priority} />
                          <span className="truncate font-mono text-caption text-muted-foreground">
                            {t.id}
                          </span>
                        </div>
                        {isRunning ? (
                          <span
                            title={STAGE_LABELS[t.stage]}
                            className="inline-flex items-center gap-1 text-micro text-[var(--state-active)]"
                          >
                            <span className="h-1.5 w-1.5 rounded-full bg-[var(--state-active)]" />
                            <span>{STAGE_LABELS[t.stage].split(" ")[0]}</span>
                          </span>
                        ) : showSubStage ? (
                          <span className="text-micro text-faint-foreground">
                            {STAGE_LABELS[t.stage]}
                          </span>
                        ) : null}
                      </div>

                      {/* Row 2: Title */}
                      <p className="mt-1.5 line-clamp-2 text-body font-medium leading-snug text-foreground">
                        {t.title}
                      </p>

                      {/* Row 3: Quiet Chips & Metadata */}
                      <div className="mt-2.5 flex flex-wrap items-center gap-1.5">
                        <KindPill kind={t.kind} />
                        {t.verify_retries > 0 ? (
                          <span
                            title={`${t.verify_retries} verify retries`}
                            className="inline-flex items-center gap-1 rounded-full bg-[var(--state-warn-soft)] px-1.5 py-0.5 font-mono text-micro tabular-nums text-[var(--state-warn)]"
                          >
                            <RotateCw className="h-2.5 w-2.5" />
                            {t.verify_retries}
                          </span>
                        ) : null}
                        {t.candidate_sha ? (
                          <span
                            className={cn(
                              "inline-flex items-center gap-1 rounded-full px-1.5 py-0.5 font-mono text-micro",
                              pinned
                                ? "bg-[var(--state-live-soft)] text-[var(--state-live)]"
                                : "bg-muted/65 text-muted-foreground",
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

                      {/* Row 4: Footer — Assignee + Run count */}
                      {latestUsage || runCount > 0 ? (
                        <div className="mt-2.5 flex items-center justify-between gap-2">
                          {latestUsage ? (
                            <div className="flex min-w-0 items-center gap-1.5">
                              <AgentAvatar
                                name={latestUsage.profile_id}
                                kind={latestUsage.agent_kind}
                                size="xs"
                              />
                              <span className="truncate text-caption text-muted-foreground">
                                {latestUsage.profile_id}
                              </span>
                            </div>
                          ) : (
                            <span />
                          )}
                          {runCount > 0 ? (
                            <span className="shrink-0 font-mono text-micro tabular-nums text-faint-foreground">
                              {runCount} {runCount === 1 ? "run" : "runs"}
                            </span>
                          ) : null}
                        </div>
                      ) : null}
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
