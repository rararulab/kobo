import { Section } from "@/components/ui/section";
import { collapseEvents, eventKindLabel, formatEventTime, plainTitle } from "@/lib/console";
import { plainMessage } from "@/lib/plain-text";
import { cn } from "@/lib/utils";
import {
  type Incident,
  type LedgerEvent,
  type SelfUpgradeState,
  getEventMessage,
  shortSha,
} from "@kobo/sdk";
import { ChevronDown } from "lucide-react";
import { useState } from "react";

const STATUS_LABEL: Record<string, string> = {
  open: "未处理",
  mitigated: "已撤回，还在修",
  resolved: "已解决",
};

/** "CI failed on main (Gate): https://…/runs/1" -> ["CI failed on main (Gate)", "https://…/runs/1"] */
export function splitSummaryUrl(summary: string): [string, string] {
  const m = summary.match(/^(.*?)[:：]?\s*(https?:\/\/\S+)\s*$/);
  return m ? [m[1] ?? summary, m[2] ?? ""] : [summary, ""];
}

interface IncidentsViewProps {
  incidents: Incident[];
  events: LedgerEvent[];
  selfUpgrade?: SelfUpgradeState;
  onSelectTicket: (ticketId: string) => void;
}

/** What an event says in plain words; a new ticket's message is its title. */
const eventText = (ev: LedgerEvent) =>
  ev.kind === "ticket.created"
    ? plainTitle(getEventMessage(ev))
    : plainMessage(getEventMessage(ev));

/** Canary headline, open incidents (resolved ones folded), and the newest ledger events. */
export function IncidentsView({
  incidents,
  events,
  selfUpgrade,
  onSelectTicket,
}: IncidentsViewProps) {
  const recentEvents = collapseEvents(events.slice(-40).reverse(), getEventMessage);
  const open = incidents.filter((i) => i.status !== "resolved");
  const resolved = incidents.filter((i) => i.status === "resolved");
  const [showResolved, setShowResolved] = useState(false);

  function renderIncident(inc: Incident) {
    const done = inc.status === "resolved";
    const [text, url] = splitSummaryUrl(inc.summary);
    return (
      <div key={inc.id} className="flex items-center gap-3 px-4 py-3">
        <span
          className={cn(
            "h-1.5 w-1.5 shrink-0 rounded-full",
            done
              ? "bg-faint-foreground"
              : inc.severity === "p0"
                ? "bg-[var(--state-danger)]"
                : "bg-[var(--state-warn)]",
          )}
        />
        <div className="min-w-0 flex-1">
          <div
            className={cn("truncate text-body", done ? "text-muted-foreground" : "text-foreground")}
            title={inc.summary}
          >
            {plainMessage(text)}
          </div>
          <div className="text-caption text-muted-foreground">
            <span className="font-mono">{inc.id}</span> · {inc.severity.toUpperCase()} ·{" "}
            {STATUS_LABEL[inc.status] ?? inc.status}
            {url ? (
              <>
                {" · "}
                <a
                  href={url}
                  target="_blank"
                  rel="noreferrer"
                  className="touch text-[var(--brand)] hover:underline"
                >
                  查看 CI
                </a>
              </>
            ) : null}
            {inc.ticket_id ? (
              <>
                {" · "}
                <button
                  type="button"
                  onClick={() => onSelectTicket(inc.ticket_id)}
                  className="cursor-pointer font-mono text-[var(--brand)] hover:underline"
                >
                  {inc.ticket_id}
                </button>
              </>
            ) : null}
          </div>
        </div>
      </div>
    );
  }

  return (
    <div className="flex flex-col gap-8">
      {selfUpgrade ? (
        <div className="flex flex-wrap items-end gap-x-10 gap-y-3 rounded-2xl border border-surface-border bg-surface px-5 py-4 shadow-[var(--surface-shadow)]">
          <div className="min-w-0 flex-1 basis-56">
            <div className="flex items-center gap-2 text-body text-foreground">
              <span
                className={cn(
                  "h-2 w-2 rounded-full",
                  selfUpgrade.frozen ? "bg-[var(--state-danger)]" : "bg-[var(--state-live)]",
                )}
              />
              {selfUpgrade.frozen ? "自升级已冻结" : "自升级正常"}
            </div>
            <div className="mt-0.5 text-label text-muted-foreground">
              当前运行 <span className="font-mono">{shortSha(selfUpgrade.last_good_sha)}</span>
              ，即最近一次通过验证的构建。
            </div>
          </div>
          {(
            [
              [selfUpgrade.upgrades_succeeded, "成功升级"],
              [selfUpgrade.upgrades_rolled_back, "已回滚"],
              [open.length, "未解决事故"],
            ] as const
          ).map(([n, label]) => (
            <div key={label}>
              <div className="text-title-lg font-semibold tabular-nums text-foreground">{n}</div>
              <div className="text-caption text-muted-foreground">{label}</div>
            </div>
          ))}
        </div>
      ) : null}

      <Section label="未解决的事故" count={open.length}>
        {open.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            没有未解决的事故。
          </div>
        ) : (
          open.map(renderIncident)
        )}
        {showResolved ? resolved.map(renderIncident) : null}
        {resolved.length > 0 ? (
          <button
            type="button"
            aria-expanded={showResolved}
            onClick={() => setShowResolved((v) => !v)}
            className="flex w-full cursor-pointer items-center justify-center gap-1 py-3 text-label text-muted-foreground hover:text-foreground"
          >
            {showResolved ? "收起已解决的" : `显示已解决 ${resolved.length} 个`}
            <ChevronDown
              className={cn("h-3.5 w-3.5 transition-transform", showResolved && "rotate-180")}
            />
          </button>
        ) : null}
      </Section>

      <Section label="事件" count={recentEvents.length} aside="实时">
        {recentEvents.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            还没有账本事件。
          </div>
        ) : (
          recentEvents.map(({ ev, count }, idx) => (
            <div
              key={`${idx}-${ev.seq}`}
              className="flex items-baseline gap-3 px-4 py-2.5 text-label"
            >
              <span className="shrink-0 whitespace-nowrap tabular-nums text-faint-foreground sm:w-20">
                {formatEventTime(ev.timestamp)}
              </span>
              <span className="min-w-0 flex-1 text-foreground [overflow-wrap:anywhere]">
                {eventText(ev) || eventKindLabel(ev.kind)}
                {count > 1 ? (
                  <span className="ml-1.5 tabular-nums text-muted-foreground">×{count}</span>
                ) : null}
                <span className="ml-2 text-caption text-faint-foreground" title={ev.kind}>
                  {eventKindLabel(ev.kind)}
                </span>
              </span>
              {ev.entity_id.includes("-T") ? (
                <button
                  type="button"
                  onClick={() => onSelectTicket(ev.entity_id)}
                  className="shrink-0 cursor-pointer font-mono text-caption text-[var(--brand)] hover:underline"
                >
                  {ev.entity_id}
                </button>
              ) : (
                <span className="shrink-0 font-mono text-caption text-muted-foreground">
                  {ev.entity_id || ev.project_id}
                </span>
              )}
            </div>
          ))
        )}
      </Section>
    </div>
  );
}
