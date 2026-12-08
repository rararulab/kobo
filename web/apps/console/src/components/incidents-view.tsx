import { Section } from "@/components/ui/section";
import { cn } from "@/lib/utils";
import {
  type Incident,
  type LedgerEvent,
  type SelfUpgradeState,
  getEventMessage,
  shortSha,
} from "@kobo/sdk";

interface IncidentsViewProps {
  incidents: Incident[];
  events: LedgerEvent[];
  selfUpgrade?: SelfUpgradeState;
  onSelectTicket: (ticketId: string) => void;
}

function hhmm(ts?: number): string {
  return ts
    ? new Date(ts * 1000).toLocaleTimeString([], {
        hour12: false,
        hour: "2-digit",
        minute: "2-digit",
      })
    : "";
}

/** Canary headline, open-then-resolved incidents, and the newest ledger events. */
export function IncidentsView({
  incidents,
  events,
  selfUpgrade,
  onSelectTicket,
}: IncidentsViewProps) {
  const recentEvents = events.slice(-40).reverse();
  const sorted = [...incidents].sort(
    (a, b) => Number(a.status === "resolved") - Number(b.status === "resolved"),
  );
  const open = incidents.filter((i) => i.status !== "resolved").length;

  return (
    <div className="flex flex-col gap-8">
      {selfUpgrade ? (
        <div className="flex flex-wrap items-end gap-x-10 gap-y-3 rounded-2xl border border-surface-border bg-surface px-5 py-4 shadow-[var(--surface-shadow)]">
          <div className="min-w-0 flex-1">
            <div className="flex items-center gap-2 text-body text-foreground">
              <span
                className={cn(
                  "h-2 w-2 rounded-full",
                  selfUpgrade.frozen ? "bg-[var(--state-danger)]" : "bg-[var(--state-live)]",
                )}
              />
              {selfUpgrade.frozen ? "Self-upgrade is frozen" : "Self-upgrade is healthy"}
            </div>
            <div className="mt-0.5 text-label text-muted-foreground">
              Running <span className="font-mono">{shortSha(selfUpgrade.last_good_sha)}</span>, the
              last build that passed verify.
            </div>
          </div>
          {(
            [
              [selfUpgrade.upgrades_succeeded, "upgrades"],
              [selfUpgrade.upgrades_rolled_back, "rolled back"],
              [open, "open incidents"],
            ] as const
          ).map(([n, label]) => (
            <div key={label}>
              <div className="text-title-lg font-semibold tabular-nums text-foreground">{n}</div>
              <div className="text-caption text-muted-foreground">{label}</div>
            </div>
          ))}
        </div>
      ) : null}

      <Section label="Incidents" count={incidents.length}>
        {sorted.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            No incidents. Every watched workflow is green.
          </div>
        ) : (
          sorted.map((inc) => {
            const resolved = inc.status === "resolved";
            return (
              <div key={inc.id} className="flex items-center gap-3 px-4 py-3">
                <span
                  className={cn(
                    "h-1.5 w-1.5 shrink-0 rounded-full",
                    resolved
                      ? "bg-faint-foreground"
                      : inc.severity === "p0"
                        ? "bg-[var(--state-danger)]"
                        : "bg-[var(--state-warn)]",
                  )}
                />
                <div className="min-w-0 flex-1">
                  <div
                    className={cn(
                      "truncate text-body",
                      resolved ? "text-muted-foreground" : "text-foreground",
                    )}
                    title={inc.summary}
                  >
                    {inc.summary}
                  </div>
                  <div className="text-caption text-muted-foreground">
                    <span className="font-mono">{inc.id}</span> · {inc.severity.toUpperCase()} ·{" "}
                    {inc.status}
                    {inc.linked_ticket_id ? (
                      <>
                        {" · "}
                        <button
                          type="button"
                          onClick={() => onSelectTicket(inc.linked_ticket_id)}
                          className="cursor-pointer font-mono text-[var(--brand)] hover:underline"
                        >
                          {inc.linked_ticket_id}
                        </button>
                      </>
                    ) : null}
                  </div>
                </div>
              </div>
            );
          })
        )}
      </Section>

      <Section label="Events" count={recentEvents.length} aside="live">
        {recentEvents.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            No ledger events yet.
          </div>
        ) : (
          recentEvents.map((ev) => (
            <div key={ev.seq} className="flex items-baseline gap-3 px-4 py-2.5 text-label">
              <span className="w-12 shrink-0 tabular-nums text-faint-foreground">
                {hhmm(ev.timestamp)}
              </span>
              <span className="min-w-0 flex-1 text-foreground">
                {getEventMessage(ev) || ev.kind}
                <span className="ml-2 text-caption text-faint-foreground">{ev.kind}</span>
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
