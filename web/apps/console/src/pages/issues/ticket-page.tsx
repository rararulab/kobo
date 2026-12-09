import { ActivityLog } from "@/components/activity-log";
import { GateCard } from "@/components/gate-card";
import { LiveRunCard } from "@/components/live-run-panel";
import { KindPill, StageIcon, TicketFlags } from "@/components/status-glyphs";
import { Button } from "@/components/ui/button";
import { Section } from "@/components/ui/section";
import { CLOSED_STAGES, TERMINAL_STAGES } from "@/lib/console";
import { DeliveryCard } from "@/pages/issues/delivery-card";
import { RunTimelineCard } from "@/pages/issues/run-timeline-card";
import { StageSteps } from "@/pages/issues/stage-steps";
import { EditTicketDialog, TicketActions } from "@/pages/issues/ticket-actions";
import { TicketSidebar } from "@/pages/issues/ticket-sidebar";
import { CollapsibleBrief, FeedbackSection } from "@/pages/issues/ticket-text";
import { mergeBySeq, useTicketHistory } from "@/pages/issues/use-ticket-history";
import type { HumanGate, KoboClient, Project, TicketLease } from "@kobo/sdk";
import {
  type ActiveRunRecord,
  type LedgerEvent,
  type ParsedRunRecord,
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  matchesTicketId,
  selectTicketActiveRuns,
  selectTicketEvents,
  selectTicketRuns,
} from "@kobo/sdk";
import { ArrowLeft, Loader2, Pencil, Play, Terminal } from "lucide-react";
import { useState } from "react";

interface TicketPageProps {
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
  project?: Project;
  /** A ticket action landed: toast it and refresh. */
  onChanged: (msg: string) => void;
}

export function TicketPage({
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
  project,
  onChanged,
}: TicketPageProps) {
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

  // Live, cancelled and failed tickets refuse every edit; only a failed one can still be retried.
  const locked = CLOSED_STAGES.has(ticket.stage);
  const [editing, setEditing] = useState(false);

  return (
    <div className="flex h-full min-h-0 flex-col">
      <div className="flex min-h-11 shrink-0 flex-wrap items-center justify-between gap-x-2 gap-y-1 border-b border-surface-border px-4 py-1.5">
        <div className="flex min-w-0 items-center gap-2">
          <Button variant="ghost" size="sm" onClick={onBack}>
            <ArrowLeft className="h-3.5 w-3.5" />
            工单
          </Button>
          <span className="text-faint-foreground">/</span>
          <span className="font-mono text-caption font-medium text-foreground">{ticket.id}</span>
          <KindPill kind={ticket.kind} />
        </div>
        {TERMINAL_STAGES.has(ticket.stage) ? null : (
          <div className="flex flex-wrap items-center gap-1.5">
            <TicketActions
              ticket={ticket}
              client={client}
              pendingGate={pendingGate}
              onDone={onChanged}
            />
            <Button
              size="icon"
              variant="ghost"
              className="h-7 w-7"
              disabled={loopTriggering}
              onClick={onTriggerLoop}
              title="立即运行工厂循环"
              aria-label="立即运行工厂循环"
            >
              {loopTriggering ? (
                <Loader2 className="h-3.5 w-3.5 animate-spin" />
              ) : (
                <Play className="h-3.5 w-3.5" />
              )}
            </Button>
          </div>
        )}
      </div>

      <div className="flex min-h-0 flex-1 flex-col overflow-y-auto lg:flex-row">
        <div className="min-w-0 flex-1 overflow-y-auto px-6 py-6 lg:px-10">
          <div className="mx-auto flex max-w-3xl flex-col gap-6">
            <div>
              <div className="mb-2 flex flex-wrap items-center gap-2">
                <StageIcon stage={ticket.stage} className="h-4 w-4" />
                <span className="text-caption font-medium text-muted-foreground">
                  {STAGE_LABELS[ticket.stage]}
                </span>
                <span className="text-faint-foreground">·</span>
                <span className="font-mono text-caption text-faint-foreground">
                  {ticket.project_id}
                </span>
                <TicketFlags ticket={ticket} project={project} />
              </div>
              <div className="flex items-start gap-2">
                <h1 className="min-w-0 flex-1 text-xl font-semibold leading-tight tracking-tight text-foreground">
                  {ticket.title}
                </h1>
                {locked ? null : (
                  <Button size="sm" variant="ghost" onClick={() => setEditing(true)}>
                    <Pencil className="h-3.5 w-3.5" />
                    编辑
                  </Button>
                )}
              </div>
              <EditTicketDialog
                ticket={ticket}
                client={client}
                open={editing}
                onOpenChange={setEditing}
                onDone={onChanged}
              />
            </div>

            <DeliveryCard ticket={ticket} slug={project?.repo_slug} />

            {pendingGate ? (
              <section
                aria-label="等你处理"
                className="overflow-hidden rounded-2xl border border-[var(--state-warn)]/40 bg-surface"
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

            <section aria-label="需求说明" className="kobo-enter">
              <h2 className="mb-2 text-label font-medium text-muted-foreground">说明</h2>
              <div className="rounded-xl border-[0.5px] border-surface-border bg-surface/60 px-5 py-4 shadow-[var(--surface-shadow)]">
                <CollapsibleBrief brief={ticket.brief || "暂无详细说明。"} />
              </div>
            </section>

            {lease ? (
              <p className="text-caption text-muted-foreground">
                工作节点 <span className="font-mono">{lease.owner}</span>{" "}
                正在处理此工单，租约到期时间{" "}
                {new Date(lease.expires_at * 1000).toLocaleTimeString()}
              </p>
            ) : null}

            <FeedbackSection ticket={ticket} client={client} onNotify={onNotify} />

            {ticketActiveRuns.length > 0 ? (
              <section aria-label="正在运行的智能体">
                <h2 className="mb-2.5 text-label font-medium text-[var(--state-active)]">
                  智能体实时输出（{ticketActiveRuns.length}）
                </h2>
                <div className="flex flex-col gap-3">
                  {ticketActiveRuns.map((ar) => (
                    <LiveRunCard key={ar.run_id} run={ar} onCopied={onCopied} />
                  ))}
                </div>
              </section>
            ) : null}

            <StageSteps stage={ticket.stage} />

            <section aria-label="智能体运行记录">
              <div className="mb-2.5 flex items-center justify-between">
                <div className="flex items-center gap-2">
                  <Terminal className="h-3.5 w-3.5 text-muted-foreground" />
                  <h2 className="text-label font-medium text-muted-foreground">
                    运行时间线（{ticketRuns.length}）
                  </h2>
                </div>
                {ticketUsage.length > 0 ? (
                  <span className="font-mono text-micro text-faint-foreground">
                    {ticketUsage.length} 次智能体调用
                  </span>
                ) : null}
              </div>

              {ticketRuns.length === 0 ? (
                <div className="rounded-xl border border-dashed border-surface-border px-4 py-8 text-center text-caption text-muted-foreground">
                  <code className="font-mono">{ticket.id}</code> 还没有运行记录。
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
              <Section label="动态" count={ticketEvents.length}>
                <ActivityLog events={ticketEvents} activeRuns={ticketActiveRuns} />
              </Section>
            ) : null}
          </div>
        </div>

        <TicketSidebar
          ticket={ticket}
          client={client}
          latestUsage={ticketUsage[0]}
          locked={locked}
          onChanged={onChanged}
        />
      </div>
    </div>
  );
}
