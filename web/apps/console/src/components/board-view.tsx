import { LiveActivityStrip, LiveTimer, lastNonEmptyLine } from "@/components/live-run-panel";
import {
  AgentAvatar,
  KindPill,
  PriorityBars,
  StageIcon,
  TicketFlags,
} from "@/components/status-glyphs";
import { plainTitle } from "@/lib/console";
import { ticketRef } from "@/lib/plain-text";
import { cn } from "@/lib/utils";
import {
  type ActiveRunRecord,
  BOARD_COLUMNS,
  type ParsedRunRecord,
  type Project,
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  isShaPinned,
  matchesTicketId,
  selectTicketActiveRuns,
  shortSha,
} from "@kobo/sdk";
import { Check, GitCommitHorizontal, RotateCw } from "lucide-react";

interface BoardViewProps {
  tickets: Ticket[];
  projects: Project[];
  usage: UsageRecord[];
  runs: ParsedRunRecord[];
  activeRuns: ActiveRunRecord[];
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

const ACTIVE_STAGES = new Set(["implementing", "verifying", "reviewing", "holdout", "releasing"]);

export function BoardView({
  tickets,
  projects,
  usage,
  runs,
  activeRuns,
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
    <div className="flex h-full flex-col">
      <LiveActivityStrip activeRuns={activeRuns} onSelectTicket={onSelectTicket} />

      <div className="scrollbar-slim flex min-h-0 flex-1 snap-x snap-mandatory gap-3 overflow-x-auto sm:snap-none">
        {BOARD_COLUMNS.map((col, colIdx) => {
          const colTickets = tickets
            .filter((t) => col.stages.includes(t.stage))
            .sort((a, b) => a.priority - b.priority);

          const representativeStage = col.stages[0] ?? "queued";

          return (
            <section
              key={col.id}
              aria-label={`${col.label}列`}
              style={{ animationDelay: `${colIdx * 30}ms` }}
              // Empty columns are hidden; phones show one column per screen.
              className={cn(
                "kobo-enter flex h-fit max-h-full w-[85vw] shrink-0 snap-start flex-col rounded-2xl bg-[var(--seg-track)] p-2 sm:w-[296px]",
                colTickets.length === 0 && "hidden",
              )}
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
                    暂无工单
                  </div>
                ) : (
                  colTickets.map((t) => {
                    const pinned = isShaPinned(t);
                    const latestUsage = findLatestAgent(t.id, usage);
                    const runCount = runCountByTicket.get(t.id) ?? 0;
                    const showSubStage = col.stages.length > 1;
                    const liveRuns = selectTicketActiveRuns(activeRuns, t.id);
                    const activeRun = liveRuns[0] ?? null;
                    const isRunning = Boolean(activeRun) || ACTIVE_STAGES.has(t.stage);
                    const liveLine = activeRun
                      ? lastNonEmptyLine(activeRun.stdout_tail || activeRun.stderr_tail)
                      : "";

                    return (
                      <button
                        key={t.id}
                        type="button"
                        onClick={() => onSelectTicket(t.id)}
                        className={cn(
                          "group relative flex w-full cursor-pointer flex-col overflow-hidden rounded-lg border-[0.5px] bg-board-card px-3 py-2.5 text-left shadow-[var(--surface-shadow)]",
                          "transition-[background-color,border-color,transform] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] active:scale-[0.99]",
                          selectedTicketId === t.id
                            ? "border-brand/60 bg-surface-selected"
                            : activeRun
                              ? "border-[var(--state-active)]/40 hover:border-[var(--state-active)]/65 hover:bg-board-card-hover"
                              : "border-board-card-border hover:border-foreground/15 hover:bg-board-card-hover",
                        )}
                      >
                        {activeRun ? (
                          <div className="kobo-shimmer-bar absolute inset-x-0 top-0 h-[2px] bg-[var(--state-active-soft)]" />
                        ) : null}

                        {/* Row 1: Priority + Identifier + Live Activity */}
                        <div className="flex items-center justify-between gap-2">
                          <div className="flex min-w-0 items-center gap-1.5">
                            <PriorityBars priority={t.priority} />
                            <span className="truncate text-caption text-faint-foreground">
                              {ticketRef(t)}
                            </span>
                          </div>
                          {isRunning ? (
                            <span
                              title={STAGE_LABELS[t.stage]}
                              className="inline-flex items-center gap-1.5 text-micro text-[var(--state-active)]"
                            >
                              <span className="relative flex h-1.5 w-1.5">
                                <span className="absolute inline-flex h-full w-full animate-ping rounded-full bg-[var(--state-active)] opacity-75" />
                                <span className="relative inline-flex h-1.5 w-1.5 rounded-full bg-[var(--state-active)]" />
                              </span>
                              {activeRun ? (
                                <LiveTimer
                                  startedAt={activeRun.started_at}
                                  fallbackMs={activeRun.elapsed_ms}
                                  className="text-micro"
                                />
                              ) : (
                                <span>{STAGE_LABELS[t.stage]}</span>
                              )}
                            </span>
                          ) : showSubStage ? (
                            <span className="text-micro text-faint-foreground">
                              {STAGE_LABELS[t.stage]}
                            </span>
                          ) : null}
                        </div>

                        {/* Row 2: Title */}
                        <p className="mt-1.5 line-clamp-2 text-body font-medium leading-snug text-foreground">
                          {plainTitle(t.title)}
                        </p>

                        {/* Optional Live Agent Console Preview Line */}
                        {activeRun ? (
                          <div className="mt-2 truncate rounded-md bg-[var(--code-bg)] px-2 py-1 font-mono text-micro text-muted-foreground">
                            {liveLine || `$ ${activeRun.command || activeRun.run_id}`}
                          </div>
                        ) : null}

                        {/* Row 3: Quiet Chips & Metadata */}
                        <div className="mt-2.5 flex flex-wrap items-center gap-1.5">
                          <KindPill kind={t.kind} />
                          <TicketFlags
                            ticket={t}
                            project={projects.find((p) => p.id === t.project_id)}
                          />
                          {t.verify_retries > 0 ? (
                            <span
                              title={`验证重试 ${t.verify_retries} 次`}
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
                                {runCount} 次运行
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
        {/* Scroll containers drop trailing padding: keep the last column clear of the edge. */}
        <div aria-hidden className="w-px shrink-0" />
      </div>
    </div>
  );
}
