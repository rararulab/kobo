import { LiveTimer } from "@/components/live-run-panel";
import { type ActivityTone, describeEvent } from "@/lib/activity";
import { collapseEvents, formatEventTime } from "@/lib/console";
import { cn } from "@/lib/utils";
import {
  type ActiveRunRecord,
  type LedgerEvent,
  STAGE_LABELS,
  type Ticket,
  type TicketStage,
  getEventMessage,
  inferRunStage,
  matchesTicketId,
} from "@kobo/sdk";
import type { ReactNode } from "react";

const DOT: Record<ActivityTone, string> = {
  live: "bg-[var(--state-live)]",
  warn: "bg-[var(--state-warn)]",
  danger: "bg-[var(--state-danger)]",
  idle: "bg-faint-foreground",
};

/** Who, did what, to which ticket: one line that wraps as whole parts on a phone. */
const SENTENCE = "flex min-h-[22px] min-w-0 flex-wrap items-center gap-x-1.5 gap-y-0.5";

/** One step on the rail; the line runs to the next step and stops at the last. */
function Step({ dot, time, children }: { dot: ReactNode; time: ReactNode; children: ReactNode }) {
  return (
    <li className="group relative flex items-start gap-3 pb-4 last:pb-0">
      <span
        aria-hidden
        className="absolute top-[18px] bottom-[-2px] left-[3.5px] w-px bg-surface-border group-last:hidden"
      />
      <span aria-hidden className="relative mt-[7px] flex h-2 w-2 shrink-0">
        {dot}
      </span>
      <div className="min-w-0 flex-1 text-label text-muted-foreground">{children}</div>
      <span className="shrink-0 text-caption leading-[22px] tabular-nums text-faint-foreground">
        {time}
      </span>
    </li>
  );
}

/**
 * What happened, newest first, as a story: a rail of dots, one sentence each, the ticket as a chip.
 * Runs in flight lead with a pulsing dot. Goes inside a `Section`.
 */
export function ActivityLog({
  events,
  activeRuns = [],
  tickets,
  onOpenTicket,
  limit = 20,
}: {
  /** Newest first. */
  events: readonly LedgerEvent[];
  activeRuns?: readonly ActiveRunRecord[];
  /** Name the ticket on each step; leave out on a ticket's own page. */
  tickets?: readonly Ticket[];
  onOpenTicket?: (id: string) => void;
  limit?: number;
}) {
  const chip = (t: Ticket | undefined) =>
    t ? (
      <button
        type="button"
        onClick={() => onOpenTicket?.(t.id)}
        title={t.id}
        className="max-w-full cursor-pointer truncate rounded-md bg-muted px-1.5 text-caption leading-[22px] text-foreground transition-colors duration-150 hover:bg-surface-selected"
      >
        {t.title}
      </button>
    ) : null;

  return (
    <ol className="px-5 py-4">
      {activeRuns.map((run) => (
        <Step
          key={run.run_id}
          dot={
            <>
              <span className="absolute inset-0 animate-ping rounded-full bg-[var(--state-active)] opacity-60" />
              <span className="relative h-2 w-2 rounded-full bg-[var(--state-active)]" />
            </>
          }
          time={<LiveTimer startedAt={run.started_at} fallbackMs={run.elapsed_ms} />}
        >
          <div className={SENTENCE}>
            <span className="font-medium text-foreground">智能体</span>
            <span>
              正在运行：{STAGE_LABELS[inferRunStage(run.run_id) as TicketStage] ?? "处理中"}
            </span>
            {chip(tickets?.find((t) => matchesTicketId(run.run_id, t.id)))}
          </div>
        </Step>
      ))}
      {collapseEvents(events, getEventMessage)
        .slice(0, limit)
        .map(({ ev, count }) => {
          const a = describeEvent(ev);
          const ticket = tickets?.find((t) => t.id === ev.entity_id);
          // The chip already says it when the message is just the ticket's title.
          const detail = a.detail === ticket?.title ? "" : a.detail;
          return (
            <Step
              key={ev.seq}
              dot={<span className={cn("h-2 w-2 rounded-full", DOT[a.tone])} />}
              time={formatEventTime(ev.timestamp)}
            >
              <div className={SENTENCE}>
                <span className="font-medium text-foreground">{a.who}</span>
                <span
                  title={ev.kind}
                  className={a.tone === "danger" ? "text-[var(--state-danger)]" : undefined}
                >
                  {a.action}
                </span>
                {count > 1 ? <span className="tabular-nums">×{count}</span> : null}
                {chip(ticket)}
                {tickets && !ticket && ev.entity_id && ev.entity_id !== ev.project_id ? (
                  <span className="font-mono text-caption">{ev.entity_id}</span>
                ) : null}
              </div>
              {detail ? (
                <p
                  title={detail}
                  className="mt-0.5 line-clamp-2 text-caption [overflow-wrap:anywhere]"
                >
                  {detail}
                </p>
              ) : null}
            </Step>
          );
        })}
    </ol>
  );
}
