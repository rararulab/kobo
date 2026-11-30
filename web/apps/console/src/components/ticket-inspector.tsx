import { stageBadgeVariant } from "@/components/pipeline-view";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import {
  type LedgerEvent,
  PIPELINE_STEPS,
  type RunRecord,
  STAGE_LABELS,
  type Ticket,
  formatDurationMs,
  inferRunStage,
  isShaPinned,
  selectTicketEvents,
  selectTicketRuns,
  stripAnsi,
} from "@kobo/sdk";
import { Check, ChevronDown, ChevronRight, X } from "lucide-react";
import { useState } from "react";

interface TicketInspectorProps {
  ticket: Ticket | null;
  runs: RunRecord[];
  events: LedgerEvent[];
  onClose: () => void;
}

function fmtEventTime(ts: number): string {
  if (!ts) return "—";
  return new Date(ts * 1000).toLocaleTimeString([], {
    hour12: false,
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

export function TicketInspector({ ticket, runs, events, onClose }: TicketInspectorProps) {
  const [expandedRuns, setExpandedRuns] = useState<Record<string, boolean>>({});

  if (!ticket) return null;
  const curIdx = PIPELINE_STEPS.indexOf(ticket.stage);
  const pinned = isShaPinned(ticket);
  const ticketRuns = selectTicketRuns(runs, ticket.id);
  const ticketEvents = selectTicketEvents(events, ticket.id);

  function toggleRun(key: string, defaultExpanded: boolean) {
    setExpandedRuns((prev) => ({
      ...prev,
      [key]: !(prev[key] ?? defaultExpanded),
    }));
  }

  return (
    <aside
      aria-label="Ticket inspector"
      className="flex h-full w-[440px] shrink-0 flex-col border-l border-border bg-sidebar max-lg:fixed max-lg:inset-y-0 max-lg:right-0 max-lg:z-20 max-lg:w-[min(440px,94vw)]"
    >
      <div className="flex h-11 shrink-0 items-center justify-between border-b border-border px-3.5">
        <div className="flex items-center gap-2">
          <span className="font-mono text-xs text-muted-foreground">{ticket.id}</span>
          <Badge variant={stageBadgeVariant(ticket.stage)}>
            {STAGE_LABELS[ticket.stage] ?? ticket.stage}
          </Badge>
          {pinned ? (
            <Badge variant="live">
              <Check className="h-3 w-3" />
              SHA pinned
            </Badge>
          ) : null}
        </div>
        <Button variant="ghost" size="icon" onClick={onClose} aria-label="Close inspector">
          <X className="h-4 w-4" />
        </Button>
      </div>

      <div className="flex flex-1 flex-col gap-4 overflow-y-auto p-3.5">
        <h2 className="text-[15px] font-semibold leading-snug">{ticket.title}</h2>

        <div className="flex flex-wrap gap-1">
          {PIPELINE_STEPS.map((step, idx) => (
            <span
              key={step}
              className={cn(
                "rounded border px-1.5 py-0.5 text-[11px]",
                step === ticket.stage
                  ? "border-primary bg-primary/15 font-medium text-foreground"
                  : curIdx > idx
                    ? "border-transparent bg-[var(--state-live-soft)] text-[var(--state-live)]"
                    : "border-border text-muted-foreground",
              )}
            >
              {STAGE_LABELS[step]}
            </span>
          ))}
        </div>

        <div className="grid grid-cols-[112px_1fr] gap-x-2.5 gap-y-1.5 rounded-md border border-border bg-card p-2.5 text-xs">
          <span className="text-muted-foreground">Project</span>
          <span className="font-mono">{ticket.project_id}</span>
          <span className="text-muted-foreground">Kind / Priority</span>
          <span className="font-mono">
            {ticket.kind} · P{ticket.priority}
          </span>
          <span className="text-muted-foreground">Retries</span>
          <span className="font-mono">
            verify {ticket.verify_retries} · research {ticket.research_rounds}
          </span>
          <span className="text-muted-foreground">Budget</span>
          <span className="font-mono tabular-nums">
            {ticket.spent_cents} / {ticket.budget_cents}c
          </span>
          <span className="text-muted-foreground">Candidate SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.candidate_sha || "—"}</span>
          <span className="text-muted-foreground">Verified SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.verified_sha || "—"}</span>
          <span className="text-muted-foreground">Reviewed SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.reviewed_sha || "—"}</span>
          <span className="text-muted-foreground">Holdout SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.holdout_sha || "—"}</span>
        </div>

        <div>
          <div className="mb-1.5 text-[11px] font-medium text-muted-foreground">Brief</div>
          <p className="max-w-[65ch] whitespace-pre-wrap text-xs text-muted-foreground">
            {ticket.brief || "No brief provided."}
          </p>
        </div>

        <section className="flex flex-col gap-2.5">
          <div className="flex items-center justify-between">
            <span className="text-[11px] font-semibold uppercase tracking-wide text-muted-foreground">
              Execution Timeline
            </span>
            <span className="font-mono text-[11px] text-muted-foreground">
              {ticketRuns.length} runs · {ticketEvents.length} events
            </span>
          </div>

          {ticketRuns.length === 0 ? (
            <p className="text-xs text-muted-foreground">
              No execution runs recorded for {ticket.id} yet.
            </p>
          ) : (
            <div className="flex flex-col gap-2">
              {ticketRuns.map((run, idx) => {
                const runKey = `${ticket.id}:${run.file_name}`;
                const defaultOpen = idx === 0;
                const isOpen = expandedRuns[runKey] ?? defaultOpen;
                const passed = run.exit_code === 0;
                const cleanStdout = stripAnsi(run.stdout);
                const cleanStderr = stripAnsi(run.stderr);

                return (
                  <div
                    key={run.file_name}
                    className="overflow-hidden rounded-md border border-border bg-card"
                  >
                    <button
                      type="button"
                      onClick={() => toggleRun(runKey, defaultOpen)}
                      className="flex w-full items-center justify-between gap-2 px-2.5 py-2 text-left transition-colors hover:bg-accent/55 cursor-pointer"
                    >
                      <div className="flex min-w-0 items-center gap-1.5">
                        {isOpen ? (
                          <ChevronDown className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
                        ) : (
                          <ChevronRight className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
                        )}
                        <Badge variant="active">{inferRunStage(run.run_id)}</Badge>
                        <Badge variant={passed ? "live" : "danger"} className="font-mono">
                          {passed ? "PASS" : `EXIT ${run.exit_code}`}
                        </Badge>
                      </div>
                      <span className="shrink-0 font-mono text-[11px] tabular-nums text-muted-foreground">
                        {formatDurationMs(run.duration_ms)}
                      </span>
                    </button>

                    {isOpen ? (
                      <div className="space-y-2 border-t border-border bg-[var(--code-bg)] p-2.5">
                        <div className="max-h-20 overflow-auto whitespace-pre-wrap break-words font-mono text-[11px] text-muted-foreground">
                          <span className="text-foreground">{run.run_id}</span>
                          {run.command ? ` · $ ${run.command}` : ""}
                        </div>

                        {cleanStdout ? (
                          <div>
                            <div className="mb-1 text-[10px] font-semibold uppercase tracking-wide text-muted-foreground">
                              stdout
                            </div>
                            <pre className="m-0 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded border border-border bg-card/50 p-2 font-mono text-[11px] leading-relaxed text-foreground">
                              {cleanStdout}
                            </pre>
                          </div>
                        ) : null}

                        {cleanStderr ? (
                          <div>
                            <div className="mb-1 text-[10px] font-semibold uppercase tracking-wide text-[var(--state-danger)]">
                              stderr
                            </div>
                            <pre className="m-0 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded border border-[var(--state-danger)]/40 bg-[var(--state-danger-soft)] p-2 font-mono text-[11px] leading-relaxed text-[var(--state-danger)]">
                              {cleanStderr}
                            </pre>
                          </div>
                        ) : null}

                        {!cleanStdout && !cleanStderr ? (
                          <div className="font-mono text-[11px] text-muted-foreground">
                            (no output captured)
                          </div>
                        ) : null}
                      </div>
                    ) : null}
                  </div>
                );
              })}
            </div>
          )}

          {ticketEvents.length > 0 ? (
            <div className="mt-1 flex flex-col gap-1.5">
              <div className="text-[11px] font-medium text-muted-foreground">
                Related Ledger Events ({ticketEvents.length})
              </div>
              <div className="flex flex-col divide-y divide-border rounded-md border border-border bg-card">
                {ticketEvents.map((ev) => (
                  <div key={ev.seq} className="flex flex-col gap-1 px-2.5 py-2 text-xs">
                    <div className="flex items-center justify-between gap-2">
                      <div className="flex min-w-0 items-center gap-1.5">
                        <span className="font-mono text-[11px] tabular-nums text-muted-foreground">
                          #{ev.seq}
                        </span>
                        <Badge>{ev.kind}</Badge>
                        <span className="truncate text-[11px] text-muted-foreground">
                          {ev.actor}
                        </span>
                      </div>
                      <span className="shrink-0 font-mono text-[11px] tabular-nums text-muted-foreground">
                        {fmtEventTime(ev.timestamp)}
                      </span>
                    </div>
                    <p className="m-0 whitespace-pre-wrap break-words text-[11.5px] text-foreground/90">
                      {ev.message || "—"}
                    </p>
                  </div>
                ))}
              </div>
            </div>
          ) : null}
        </section>
      </div>
    </aside>
  );
}
