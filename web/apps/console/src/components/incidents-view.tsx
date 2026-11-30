import { Badge } from "@/components/ui/badge";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import type { Incident, LedgerEvent, SelfUpgradeState } from "@kobo/sdk";

function fmtTime(ts: number): string {
  if (!ts) return "—";
  return new Date(ts * 1000).toLocaleTimeString([], {
    hour12: false,
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

interface IncidentsViewProps {
  incidents: Incident[];
  events: LedgerEvent[];
  selfUpgrade?: SelfUpgradeState;
  onSelectTicket: (ticketId: string) => void;
}

export function IncidentsView({
  incidents,
  events,
  selfUpgrade,
  onSelectTicket,
}: IncidentsViewProps) {
  const orderedIncidents = [...incidents].reverse();
  const orderedEvents = [...events].reverse();

  return (
    <div>
      <section className="border-b border-border p-4">
        <h2 className="mb-2.5 text-[13px] font-semibold">
          Self-Upgrade Canary &amp; Incidents ({orderedIncidents.length})
        </h2>
        <div className="mb-3 grid grid-cols-[120px_1fr] gap-y-1.5 rounded-md border border-border bg-card p-2.5 text-xs">
          <span className="text-muted-foreground">Canary State</span>
          <span className="font-mono">
            {selfUpgrade?.frozen ? "FROZEN" : "ACTIVE"} ({selfUpgrade?.upgrades_succeeded ?? 0}{" "}
            promoted / {selfUpgrade?.upgrades_rolled_back ?? 0} rolled back)
          </span>
          <span className="text-muted-foreground">Last Good SHA</span>
          <span className="font-mono">{selfUpgrade?.last_good_sha || "—"}</span>
        </div>

        {orderedIncidents.length === 0 ? (
          <p className="text-xs text-muted-foreground">No production or CI incidents logged.</p>
        ) : (
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>ID</TableHead>
                <TableHead>Severity</TableHead>
                <TableHead>Fingerprint</TableHead>
                <TableHead>Hits</TableHead>
                <TableHead>Ticket</TableHead>
                <TableHead>Status</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {orderedIncidents.map((inc) => (
                <TableRow
                  key={inc.id}
                  onClick={() => inc.linked_ticket_id && onSelectTicket(inc.linked_ticket_id)}
                  className="cursor-pointer"
                >
                  <TableCell className="font-mono text-muted-foreground">{inc.id}</TableCell>
                  <TableCell>
                    <Badge variant={inc.severity === "p0" ? "danger" : "warn"}>
                      {inc.severity}
                    </Badge>
                  </TableCell>
                  <TableCell className="font-mono">{inc.fingerprint}</TableCell>
                  <TableCell className="font-mono tabular-nums">{inc.occurrences}</TableCell>
                  <TableCell className="font-mono text-muted-foreground">
                    {inc.linked_ticket_id}
                  </TableCell>
                  <TableCell>
                    <Badge variant={inc.status === "resolved" ? "live" : "danger"}>
                      {inc.status}
                    </Badge>
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </section>

      <section className="p-4">
        <h2 className="mb-2.5 text-[13px] font-semibold">
          Ledger Event Stream ({orderedEvents.length})
        </h2>
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>Seq</TableHead>
              <TableHead>Time</TableHead>
              <TableHead>Kind</TableHead>
              <TableHead>Actor</TableHead>
              <TableHead>Entity</TableHead>
              <TableHead>Detail</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {orderedEvents.map((ev) => (
              <TableRow key={ev.seq}>
                <TableCell className="font-mono tabular-nums text-muted-foreground">
                  #{ev.seq}
                </TableCell>
                <TableCell className="font-mono text-muted-foreground">
                  {fmtTime(ev.timestamp)}
                </TableCell>
                <TableCell className="font-mono">{ev.kind}</TableCell>
                <TableCell>{ev.actor}</TableCell>
                <TableCell className="font-mono text-muted-foreground">{ev.entity_id}</TableCell>
                <TableCell
                  className="max-w-[42ch] truncate text-muted-foreground"
                  title={ev.message}
                >
                  {ev.message || "—"}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </section>
    </div>
  );
}
