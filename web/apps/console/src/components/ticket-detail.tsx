import { GateCard } from "@/components/gate-card";
import { LiveRunCard } from "@/components/live-run-panel";
import { MarkdownContent } from "@/components/markdown-content";
import { AgentAvatar, KindPill, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import type { HumanGate, KoboClient, TicketLease } from "@kobo/sdk";
import {
  type ActiveRunRecord,
  type LedgerEvent,
  PIPELINE_STEPS,
  type ParsedRunRecord,
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  formatDuration,
  formatUsd,
  getEventMessage,
  isShaPinned,
  matchesTicketId,
  selectTicketActiveRuns,
  selectTicketEvents,
  selectTicketRuns,
  shortSha,
} from "@kobo/sdk";
import {
  ArrowLeft,
  Check,
  ChevronDown,
  ChevronRight,
  Clock,
  Copy,
  GitCommitHorizontal,
  Loader2,
  Play,
  Terminal,
} from "lucide-react";
import { useEffect, useState } from "react";

interface TicketDetailProps {
  client: KoboClient;
  lease?: TicketLease;
  onNotify: (msg: string) => void;
  ticket: Ticket;
  runs: ParsedRunRecord[];
  activeRuns: ActiveRunRecord[];
  usage: UsageRecord[];
  events: LedgerEvent[];
  loopTriggering: boolean;
  onBack: () => void;
  onTriggerLoop: () => void;
  onCopied: () => void;
  /** A decision this ticket is waiting on, answered right here. */
  pendingGate?: HumanGate;
  onGateResolved: (msg: string) => void;
}

function RunTimelineCard({
  run,
  defaultExpanded,
  onCopied,
}: {
  run: ParsedRunRecord;
  defaultExpanded: boolean;
  onCopied: () => void;
}) {
  const [expanded, setExpanded] = useState(defaultExpanded);
  const [tab, setTab] = useState<"stdout" | "stderr">(
    run.stderr && !run.stdout ? "stderr" : "stdout",
  );

  const ok = run.exit_code === 0;
  const failed = run.exit_code !== null && run.exit_code !== 0;

  async function copyOutput() {
    const content = [
      run.command ? `$ ${run.command}` : "",
      run.stdout ? `--- STDOUT ---\n${run.stdout}` : "",
      run.stderr ? `--- STDERR ---\n${run.stderr}` : "",
    ]
      .filter(Boolean)
      .join("\n\n");
    try {
      await navigator.clipboard.writeText(content);
      onCopied();
    } catch {
      // ignore clipboard restrictions
    }
  }

  return (
    <div className="overflow-hidden rounded-xl border-[0.5px] border-surface-border bg-surface shadow-[var(--surface-shadow)]">
      <button
        type="button"
        onClick={() => setExpanded((v) => !v)}
        className="flex w-full cursor-pointer items-center gap-2.5 px-3.5 py-2.5 text-left transition-colors duration-150 hover:bg-surface-hover/70"
      >
        {expanded ? (
          <ChevronDown className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
        ) : (
          <ChevronRight className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
        )}
        <span className="rounded-md bg-surface-raised px-1.5 py-0.5 font-mono text-[10.5px] font-medium uppercase text-foreground">
          {run.stage}
        </span>
        <span className="min-w-0 flex-1 truncate font-mono text-[11.5px] text-muted-foreground">
          {run.command || run.run_id}
        </span>
        <span className="hidden items-center gap-1 font-mono text-[11px] text-faint-foreground sm:inline-flex">
          <Clock className="h-3 w-3" />
          {formatDuration(run.duration_ms)}
        </span>
        <Badge variant={ok ? "live" : failed ? "danger" : "default"}>
          {run.exit_code === null ? "LOG" : `EXIT ${run.exit_code}`}
        </Badge>
      </button>

      <div className="kobo-accordion" data-open={expanded ? "true" : "false"}>
        <div>
          <div className="border-t border-surface-border bg-[var(--code-bg)]">
            <div className="flex flex-wrap items-center justify-between gap-2 border-b border-surface-border/70 px-3.5 py-2">
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => setTab("stdout")}
                  className={cn(
                    "cursor-pointer rounded-md px-2 py-0.5 font-mono text-[11px] transition-colors",
                    tab === "stdout"
                      ? "bg-surface-selected text-foreground"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  STDOUT ({run.stdout.length}B)
                </button>
                <button
                  type="button"
                  onClick={() => setTab("stderr")}
                  className={cn(
                    "cursor-pointer rounded-md px-2 py-0.5 font-mono text-[11px] transition-colors",
                    tab === "stderr"
                      ? "bg-surface-selected text-foreground"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  STDERR ({run.stderr.length}B)
                </button>
              </div>
              <div className="flex items-center gap-2">
                <span className="font-mono text-[10.5px] text-faint-foreground">
                  {run.file_name}
                </span>
                <Button variant="ghost" size="sm" onClick={() => void copyOutput()}>
                  <Copy className="h-3 w-3" />
                  Copy
                </Button>
              </div>
            </div>

            {run.command ? (
              <div className="border-b border-surface-border/50 px-3.5 py-1.5 font-mono text-[11px] text-primary">
                $ {run.command}
              </div>
            ) : null}

            <pre className="scrollbar-slim m-0 max-h-80 overflow-auto whitespace-pre-wrap break-words px-3.5 py-3 font-mono text-[11.5px] leading-relaxed text-muted-foreground">
              {tab === "stdout" ? run.stdout || "(empty stdout)" : run.stderr || "(empty stderr)"}
            </pre>
          </div>
        </div>
      </div>
    </div>
  );
}

export function TicketDetail({
  ticket,
  runs,
  activeRuns,
  usage,
  events,
  loopTriggering,
  onBack,
  onTriggerLoop,
  onCopied,
  client,
  onNotify,
  lease,
  pendingGate,
  onGateResolved,
}: TicketDetailProps) {
  const stepIdx = PIPELINE_STEPS.indexOf(ticket.stage);
  const pinned = isShaPinned(ticket);
  const budgetPct =
    ticket.budget_cents > 0
      ? Math.min(100, Math.round((ticket.spent_cents / ticket.budget_cents) * 100))
      : 0;

  const ticketActiveRuns = selectTicketActiveRuns(activeRuns, ticket.id);
  const ticketRuns = selectTicketRuns(runs, ticket.id);
  const ticketUsage = usage
    .filter((u) => matchesTicketId(u.run_id, ticket.id))
    .slice()
    .reverse();
  // Refetch when telemetry shows a newer event for this ticket or its stage moves.
  const recent = selectTicketEvents(events, ticket.id);
  const history = useTicketHistory(client, ticket.id, `${ticket.stage}:${recent[0]?.seq ?? 0}`);
  const ticketEvents = selectTicketEvents(mergeBySeq(history, events), ticket.id);

  const latestUsage = ticketUsage[0] ?? null;

  return (
    <div className="flex h-full min-h-0 flex-col">
      <div className="flex h-11 shrink-0 items-center justify-between border-b border-surface-border px-4">
        <div className="flex min-w-0 items-center gap-2">
          <Button variant="ghost" size="sm" onClick={onBack}>
            <ArrowLeft className="h-3.5 w-3.5" />
            Issues
          </Button>
          <span className="text-faint-foreground">/</span>
          <span className="font-mono text-xs font-medium text-foreground">{ticket.id}</span>
          <KindPill kind={ticket.kind} />
        </div>
        <div className="flex items-center gap-2">
          {ticket.stage !== "live" && ticket.stage !== "rejected" ? (
            <Button size="sm" variant="secondary" disabled={loopTriggering} onClick={onTriggerLoop}>
              {loopTriggering ? (
                <Loader2 className="h-3.5 w-3.5 animate-spin" />
              ) : (
                <Play className="h-3.5 w-3.5 text-[var(--state-live)]" />
              )}
              Run Loop Now
            </Button>
          ) : null}
        </div>
      </div>

      <div className="flex min-h-0 flex-1 flex-col overflow-y-auto lg:flex-row">
        <div className="min-w-0 flex-1 overflow-y-auto px-6 py-6 lg:px-10">
          <div className="mx-auto flex max-w-3xl flex-col gap-6">
            <div>
              <div className="mb-2 flex flex-wrap items-center gap-2">
                <StageIcon stage={ticket.stage} className="h-4 w-4" />
                <span className="text-xs font-medium text-muted-foreground">
                  {STAGE_LABELS[ticket.stage]}
                </span>
                <span className="text-faint-foreground">·</span>
                <span className="font-mono text-xs text-faint-foreground">{ticket.project_id}</span>
              </div>
              <h1 className="text-xl font-semibold leading-tight tracking-tight text-foreground">
                {ticket.title}
              </h1>
            </div>

            {pendingGate ? (
              <section
                aria-label="Waiting on you"
                className="overflow-hidden rounded-xl border border-[var(--state-warn)]/40 bg-[var(--state-warn-soft)]"
              >
                <GateCard
                  gate={pendingGate}
                  ticket={ticket}
                  client={client}
                  onResolved={onGateResolved}
                  inline
                />
              </section>
            ) : null}

            <section aria-label="Specification brief" className="kobo-enter">
              <h2 className="mb-2 text-micro font-medium uppercase tracking-wider text-faint-foreground">
                Brief
              </h2>
              <div className="rounded-xl border-[0.5px] border-surface-border bg-surface/60 px-5 py-4 shadow-[var(--surface-shadow)]">
                <MarkdownContent content={ticket.brief || "No detailed brief provided."} />
              </div>
            </section>

            {lease ? (
              <p className="text-xs text-muted-foreground">
                Worker <span className="font-mono">{lease.owner}</span> holds this ticket until{" "}
                {new Date(lease.expires_at * 1000).toLocaleTimeString()}
              </p>
            ) : null}

            <FeedbackSection ticket={ticket} client={client} onNotify={onNotify} />

            {ticketActiveRuns.length > 0 ? (
              <section aria-label="Live running agent">
                <h2 className="mb-2.5 text-micro font-medium uppercase tracking-wider text-[var(--state-active)]">
                  Live Agent Output ({ticketActiveRuns.length})
                </h2>
                <div className="flex flex-col gap-3">
                  {ticketActiveRuns.map((ar) => (
                    <LiveRunCard key={ar.run_id} run={ar} onCopied={onCopied} />
                  ))}
                </div>
              </section>
            ) : null}

            <section aria-label="Pipeline progress">
              <div className="mb-2 flex items-center justify-between">
                <h2 className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                  Pipeline Lifecycle
                </h2>
                <span className="font-mono text-[11px] text-muted-foreground">
                  {stepIdx >= 0 ? `Step ${stepIdx + 1} / ${PIPELINE_STEPS.length}` : ticket.stage}
                </span>
              </div>
              <div className="grid grid-cols-7 gap-1.5">
                {PIPELINE_STEPS.map((st, idx) => {
                  const done = stepIdx >= 0 && idx < stepIdx;
                  const current = idx === stepIdx;
                  return (
                    <div key={st} className="flex flex-col gap-1.5">
                      <div
                        className={cn(
                          "h-1.5 rounded-full transition-colors",
                          done && "bg-[var(--state-live)]",
                          current && "bg-[var(--state-active)]",
                          !done && !current && "bg-surface-border",
                        )}
                      />
                      <span
                        className={cn(
                          "truncate text-[10.5px]",
                          current
                            ? "font-semibold text-foreground"
                            : done
                              ? "text-muted-foreground"
                              : "text-faint-foreground",
                        )}
                      >
                        {STAGE_LABELS[st].split(" ")[0]}
                      </span>
                    </div>
                  );
                })}
              </div>
            </section>

            <section aria-label="Agent execution runs">
              <div className="mb-2.5 flex items-center justify-between">
                <div className="flex items-center gap-2">
                  <Terminal className="h-3.5 w-3.5 text-muted-foreground" />
                  <h2 className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                    Execution Timeline ({ticketRuns.length})
                  </h2>
                </div>
                {ticketUsage.length > 0 ? (
                  <span className="font-mono text-[11px] text-faint-foreground">
                    {ticketUsage.length} agent {ticketUsage.length === 1 ? "call" : "calls"}
                  </span>
                ) : null}
              </div>

              {ticketRuns.length === 0 ? (
                <div className="rounded-xl border border-dashed border-surface-border px-4 py-8 text-center text-xs text-muted-foreground">
                  No execution run receipts captured for{" "}
                  <code className="font-mono">{ticket.id}</code> yet.
                </div>
              ) : (
                <div className="flex flex-col gap-2.5">
                  {ticketRuns.map((run, idx) => (
                    <RunTimelineCard
                      key={run.file_name}
                      run={run}
                      defaultExpanded={idx === 0}
                      onCopied={onCopied}
                    />
                  ))}
                </div>
              )}
            </section>

            {ticketEvents.length > 0 ? (
              <section aria-label="Activity stream">
                <h2 className="mb-2.5 text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                  Activity Stream ({ticketEvents.length})
                </h2>
                <div className="divide-y divide-surface-border/60 rounded-xl border border-surface-border bg-surface/50">
                  {ticketEvents.slice(0, 20).map((ev) => (
                    <div key={ev.seq} className="flex items-start gap-3 px-3.5 py-2.5 text-xs">
                      <span className="shrink-0 font-mono text-[10.5px] text-faint-foreground">
                        #{ev.seq}
                      </span>
                      <Badge variant="default" className="shrink-0 font-mono text-[10px]">
                        {ev.kind}
                      </Badge>
                      <span className="min-w-0 flex-1 text-foreground">
                        {getEventMessage(ev) || ev.actor}
                      </span>
                      <span className="shrink-0 font-mono text-[10.5px] text-faint-foreground">
                        {ev.timestamp
                          ? new Date(ev.timestamp * 1000).toLocaleTimeString([], { hour12: false })
                          : ""}
                      </span>
                    </div>
                  ))}
                </div>
              </section>
            ) : null}
          </div>
        </div>

        <aside
          aria-label="Issue properties"
          className="w-full shrink-0 border-t border-surface-border bg-surface/40 p-5 lg:w-[284px] lg:border-l lg:border-t-0"
        >
          <div className="flex flex-col gap-5">
            <div>
              <h2 className="mb-3 text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                Properties
              </h2>
              <dl className="grid grid-cols-[92px_1fr] items-center gap-y-2.5 text-xs">
                <dt className="text-muted-foreground">Status</dt>
                <dd className="flex items-center gap-1.5 font-medium text-foreground">
                  <StageIcon stage={ticket.stage} />
                  {STAGE_LABELS[ticket.stage]}
                </dd>

                <dt className="text-muted-foreground">Priority</dt>
                <dd className="flex items-center gap-1.5 font-mono text-foreground">
                  <PriorityBars priority={ticket.priority} />P{ticket.priority}
                </dd>

                <dt className="text-muted-foreground">Project</dt>
                <dd className="font-mono text-foreground">{ticket.project_id}</dd>

                <dt className="text-muted-foreground">Assignee</dt>
                <dd className="flex items-center gap-1.5">
                  {latestUsage ? (
                    <>
                      <AgentAvatar
                        name={latestUsage.profile_id}
                        kind={latestUsage.agent_kind}
                        size="xs"
                      />
                      <span className="truncate font-mono text-[11.5px] text-foreground">
                        {latestUsage.profile_id}
                      </span>
                    </>
                  ) : (
                    <span className="text-faint-foreground">Auto-routed</span>
                  )}
                </dd>

                <dt className="text-muted-foreground">Retries</dt>
                <dd className="font-mono text-foreground">{ticket.verify_retries}</dd>

                <dt className="text-muted-foreground">Research</dt>
                <dd className="font-mono text-foreground">{ticket.research_rounds} rounds</dd>
              </dl>
            </div>

            <div className="border-t border-surface-border pt-4">
              <div className="mb-1.5 flex items-center justify-between text-xs">
                <span className="text-muted-foreground">Budget</span>
                <span className="font-mono text-[11.5px] tabular-nums text-foreground">
                  {formatUsd(ticket.spent_cents)} / {formatUsd(ticket.budget_cents)}
                </span>
              </div>
              <div className="h-1.5 w-full overflow-hidden rounded-full bg-surface-border">
                <div
                  className={cn(
                    "h-full rounded-full transition-[width]",
                    budgetPct > 85 ? "bg-[var(--state-warn)]" : "bg-primary",
                  )}
                  style={{ width: `${Math.max(3, budgetPct)}%` }}
                />
              </div>
            </div>

            <div className="border-t border-surface-border pt-4">
              <div className="mb-2.5 flex items-center justify-between">
                <h2 className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                  SHA Pinning Matrix
                </h2>
                <Badge variant={pinned ? "live" : "default"}>
                  {pinned ? "Pinned" : "Unpinned"}
                </Badge>
              </div>
              <div className="flex flex-col gap-2">
                {(
                  [
                    ["Candidate", ticket.candidate_sha],
                    ["Verified", ticket.verified_sha],
                    ["Reviewed", ticket.reviewed_sha],
                    ["Holdout", ticket.holdout_sha],
                  ] as const
                ).map(([label, sha]) => {
                  const matches = Boolean(
                    sha && ticket.candidate_sha && sha === ticket.candidate_sha,
                  );
                  return (
                    <div
                      key={label}
                      className="flex items-center justify-between rounded-lg border border-surface-border/70 bg-surface px-2.5 py-1.5"
                    >
                      <span className="text-[11px] text-muted-foreground">{label}</span>
                      <span
                        className={cn(
                          "inline-flex items-center gap-1 font-mono text-[11px]",
                          matches ? "text-[var(--state-live)]" : "text-foreground",
                        )}
                      >
                        {matches ? (
                          <Check className="h-3 w-3" />
                        ) : (
                          <GitCommitHorizontal className="h-3 w-3 text-faint-foreground" />
                        )}
                        {shortSha(sha)}
                      </span>
                    </div>
                  );
                })}
              </div>
            </div>
          </div>
        </aside>
      </div>
    </div>
  );
}

function FeedbackSection({
  ticket,
  client,
  onNotify,
}: {
  ticket: Ticket;
  client: KoboClient;
  onNotify: (msg: string) => void;
}) {
  const [body, setBody] = useState("");
  const [sending, setSending] = useState(false);
  const deps = ticket.blocked_by ?? [];

  async function send() {
    const text = body.trim();
    if (!text) return;
    setSending(true);
    try {
      await client.commentTicket({ ticket_id: ticket.id, body: text });
      setBody("");
      onNotify(`Saved on ${ticket.id}`);
    } catch (err) {
      onNotify(`Send failed: ${err instanceof Error ? err.message : "error"}`);
    } finally {
      setSending(false);
    }
  }

  return (
    <section aria-label="Feedback" className="flex flex-col gap-2">
      <h2 className="text-micro font-medium uppercase tracking-wider text-faint-foreground">
        Feedback
      </h2>
      {deps.length > 0 ? (
        <p className="text-xs text-muted-foreground">
          Waits for: <span className="font-mono">{deps.join(", ")}</span>
        </p>
      ) : null}
      {ticket.human_feedback ? (
        <div className="rounded-lg border-[0.5px] border-surface-border bg-surface/60 px-4 py-3">
          <MarkdownContent content={ticket.human_feedback} />
        </div>
      ) : null}
      <textarea
        aria-label="Comment"
        value={body}
        onChange={(e) => setBody(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) void send();
        }}
        rows={3}
        placeholder="Feedback for the agent, or /approve [cents] · /reject · /hold · /rework <note>  (⌘↵ to send)"
        className="w-full resize-y rounded-md border border-input bg-background px-3 py-2 text-xs"
      />
      <div>
        <Button size="sm" onClick={() => void send()} disabled={sending || !body.trim()}>
          {sending ? "Sending…" : "Send"}
        </Button>
      </div>
    </section>
  );
}

/** The ticket's own event history from the API (telemetry holds only the newest 80 overall). */
function useTicketHistory(client: KoboClient, ticketId: string, version: string): LedgerEvent[] {
  const [history, setHistory] = useState<LedgerEvent[]>([]);
  // biome-ignore lint/correctness/useExhaustiveDependencies: `version` is the refetch trigger.
  useEffect(() => {
    let live = true;
    client
      .fetchTicketDetail(ticketId)
      .then((d) => {
        if (live) setHistory(Array.isArray(d.events) ? d.events : []);
      })
      .catch(() => {
        if (live) setHistory([]); // read-only snapshot mode: fall back to telemetry events
      });
    return () => {
      live = false;
    };
  }, [client, ticketId, version]);
  return history;
}

function mergeBySeq(a: readonly LedgerEvent[], b: readonly LedgerEvent[]): LedgerEvent[] {
  const bySeq = new Map<number, LedgerEvent>();
  for (const ev of a) bySeq.set(ev.seq, ev);
  for (const ev of b) bySeq.set(ev.seq, ev);
  return [...bySeq.values()];
}
