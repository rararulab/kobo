import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import {
  type Incident,
  type LedgerEvent,
  type SelfUpgradeState,
  getEventMessage,
  shortSha,
} from "@kobo/sdk";
import { Loader2, Play, ShieldCheck, Sparkles } from "lucide-react";

interface IncidentsViewProps {
  incidents: Incident[];
  events: LedgerEvent[];
  selfUpgrade?: SelfUpgradeState;
  loopTriggering: boolean;
  onSelectTicket: (ticketId: string) => void;
  onTriggerLoop: () => void;
}

export function IncidentsView({
  incidents,
  events,
  selfUpgrade,
  loopTriggering,
  onSelectTicket,
  onTriggerLoop,
}: IncidentsViewProps) {
  const recentEvents = events.slice(-40).reverse();

  return (
    <div className="flex flex-col gap-6 p-5">
      <section aria-label="Autopilots and self-upgrade status">
        <div className="mb-3 flex items-center justify-between">
          <div>
            <h2 className="text-sm font-semibold text-foreground">Autopilots & Canary</h2>
            <p className="text-xs text-muted-foreground">
              Recurring factory loops, GitHub Issue ingestion, and autonomous self-upgrade
              guardrails
            </p>
          </div>
          <Button size="sm" variant="secondary" disabled={loopTriggering} onClick={onTriggerLoop}>
            {loopTriggering ? (
              <Loader2 className="h-3.5 w-3.5 animate-spin" />
            ) : (
              <Play className="h-3.5 w-3.5 text-[var(--state-live)]" />
            )}
            Trigger Loop
          </Button>
        </div>

        <div className="grid gap-3 md:grid-cols-2">
          <div className="rounded-xl border-[0.5px] border-surface-border bg-surface p-4 shadow-[var(--surface-shadow)]">
            <div className="flex items-start justify-between gap-2">
              <div className="flex items-center gap-2.5">
                <span className="grid h-8 w-8 place-items-center rounded-lg bg-[var(--state-active-soft)] text-[var(--state-active)]">
                  <Sparkles className="h-4 w-4" />
                </span>
                <div>
                  <div className="text-[13px] font-semibold text-foreground">
                    Autonomous Factory Loop
                  </div>
                  <div className="font-mono text-[11px] text-muted-foreground">
                    launchd · every 5m · single-instance lock
                  </div>
                </div>
              </div>
              <Badge variant="live">Active</Badge>
            </div>
            <p className="mt-2.5 text-xs text-muted-foreground">
              Syncs <code className="font-mono text-foreground">kobo:auto</code> GitHub Issues,
              advances parallel sandboxes, runs holdout + CI checks, auto-merges SHA-pinned PRs, and
              pushes telemetry.
            </p>
          </div>

          <div className="rounded-xl border-[0.5px] border-surface-border bg-surface p-4 shadow-[var(--surface-shadow)]">
            <div className="flex items-start justify-between gap-2">
              <div className="flex items-center gap-2.5">
                <span className="grid h-8 w-8 place-items-center rounded-lg bg-[var(--state-live-soft)] text-[var(--state-live)]">
                  <ShieldCheck className="h-4 w-4" />
                </span>
                <div>
                  <div className="text-[13px] font-semibold text-foreground">
                    Self-Upgrade Canary
                  </div>
                  <div className="font-mono text-[11px] text-muted-foreground">
                    Last good: {shortSha(selfUpgrade?.last_good_sha)}
                  </div>
                </div>
              </div>
              <Badge variant={selfUpgrade?.frozen ? "danger" : "live"}>
                {selfUpgrade?.frozen ? "FROZEN" : "Healthy"}
              </Badge>
            </div>
            <div className="mt-3 grid grid-cols-3 gap-2 rounded-lg bg-surface-raised/60 px-3 py-2 font-mono text-xs">
              <div>
                <div className="text-[10px] uppercase text-faint-foreground">Succeeded</div>
                <div className="text-foreground">{selfUpgrade?.upgrades_succeeded ?? 0}</div>
              </div>
              <div>
                <div className="text-[10px] uppercase text-faint-foreground">Rolled Back</div>
                <div className="text-foreground">{selfUpgrade?.upgrades_rolled_back ?? 0}</div>
              </div>
              <div>
                <div className="text-[10px] uppercase text-faint-foreground">Failures</div>
                <div className="text-foreground">{selfUpgrade?.consecutive_failures ?? 0} / 2</div>
              </div>
            </div>
          </div>
        </div>
      </section>

      <section aria-label="Incidents">
        <h2 className="mb-2.5 text-sm font-semibold text-foreground">
          Incidents ({incidents.length})
        </h2>
        <div className="overflow-hidden rounded-xl border border-surface-border bg-surface">
          {incidents.length === 0 ? (
            <div className="px-4 py-8 text-center text-xs text-muted-foreground">
              Zero open incidents. All monitored CI workflows and services are green.
            </div>
          ) : (
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>ID</TableHead>
                  <TableHead>Severity</TableHead>
                  <TableHead>Status</TableHead>
                  <TableHead>Summary</TableHead>
                  <TableHead>Ticket</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {incidents.map((inc) => (
                  <TableRow key={inc.id}>
                    <TableCell className="font-mono text-muted-foreground">{inc.id}</TableCell>
                    <TableCell>
                      <Badge variant={inc.severity === "p0" ? "danger" : "warn"}>
                        {inc.severity.toUpperCase()}
                      </Badge>
                    </TableCell>
                    <TableCell>
                      <Badge variant={inc.status === "resolved" ? "live" : "warn"}>
                        {inc.status}
                      </Badge>
                    </TableCell>
                    <TableCell className="max-w-md truncate">{inc.summary}</TableCell>
                    <TableCell>
                      {inc.linked_ticket_id ? (
                        <button
                          type="button"
                          onClick={() => onSelectTicket(inc.linked_ticket_id)}
                          className="cursor-pointer font-mono text-primary hover:underline"
                        >
                          {inc.linked_ticket_id}
                        </button>
                      ) : (
                        "—"
                      )}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </div>
      </section>

      <section aria-label="Ledger event stream">
        <h2 className="mb-2.5 text-sm font-semibold text-foreground">
          Live Event Stream ({recentEvents.length})
        </h2>
        <div className="overflow-hidden rounded-xl border border-surface-border bg-surface">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead className="w-16">Seq</TableHead>
                <TableHead className="w-24">Time</TableHead>
                <TableHead className="w-36">Kind</TableHead>
                <TableHead className="w-28">Entity</TableHead>
                <TableHead>Detail</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {recentEvents.length === 0 ? (
                <TableRow>
                  <TableCell colSpan={5} className="py-8 text-center text-muted-foreground">
                    No ledger events yet.
                  </TableCell>
                </TableRow>
              ) : (
                recentEvents.map((ev) => (
                  <TableRow key={ev.seq}>
                    <TableCell className="font-mono text-faint-foreground">#{ev.seq}</TableCell>
                    <TableCell className="font-mono text-muted-foreground">
                      {ev.timestamp
                        ? new Date(ev.timestamp * 1000).toLocaleTimeString([], { hour12: false })
                        : "—"}
                    </TableCell>
                    <TableCell>
                      <Badge variant="default" className="font-mono text-[10.5px]">
                        {ev.kind}
                      </Badge>
                    </TableCell>
                    <TableCell>
                      {ev.entity_id.includes("-T") ? (
                        <button
                          type="button"
                          onClick={() => onSelectTicket(ev.entity_id)}
                          className="cursor-pointer font-mono text-primary hover:underline"
                        >
                          {ev.entity_id}
                        </button>
                      ) : (
                        <span className="font-mono text-muted-foreground">
                          {ev.entity_id || ev.project_id || "—"}
                        </span>
                      )}
                    </TableCell>
                    <TableCell className="max-w-xl break-words text-foreground">
                      {getEventMessage(ev) || ev.actor || "—"}
                    </TableCell>
                  </TableRow>
                ))
              )}
            </TableBody>
          </Table>
        </div>
      </section>
    </div>
  );
}
