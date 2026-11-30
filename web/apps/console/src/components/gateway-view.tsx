import { Badge } from "@/components/ui/badge";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { type GatewaySnapshot, type UsageRecord, isProfileCoolingDown } from "@kobo/sdk";
import { ArrowRight } from "lucide-react";

function fmtTime(ts: number): string {
  if (!ts) return "—";
  return new Date(ts * 1000).toLocaleTimeString([], {
    hour12: false,
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

interface GatewayViewProps {
  gateway?: GatewaySnapshot;
  usage: UsageRecord[];
}

export function GatewayView({ gateway, usage }: GatewayViewProps) {
  const groups = gateway?.groups ?? [];
  const profiles = gateway?.profiles ?? [];
  const recent = [...usage].reverse();
  const nowSec = Math.floor(Date.now() / 1000);

  return (
    <div>
      <section className="border-b border-border p-4">
        <h2 className="mb-2.5 text-[13px] font-semibold">Failover Routing Groups</h2>
        <div className="flex flex-wrap gap-2">
          {groups.map((g) => (
            <div
              key={g.name}
              className="flex-1 basis-[260px] rounded-md border border-border bg-card p-2.5"
            >
              <div className="mb-1.5 flex items-center justify-between font-medium">
                <span>{g.name}</span>
                <Badge>{g.strategy}</Badge>
              </div>
              <div className="flex flex-wrap items-center gap-1 font-mono text-[11.5px] text-muted-foreground">
                {g.members.map((m, idx) => (
                  <span key={m} className="inline-flex items-center gap-1">
                    {idx > 0 ? <ArrowRight className="h-3 w-3 opacity-60" /> : null}
                    <span className="text-foreground">{m}</span>
                  </span>
                ))}
              </div>
            </div>
          ))}
        </div>
      </section>

      <section className="border-b border-border p-4">
        <h2 className="mb-2.5 text-[13px] font-semibold">Agent Profiles</h2>
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>Profile</TableHead>
              <TableHead>Kind</TableHead>
              <TableHead>Approval</TableHead>
              <TableHead>Timeout</TableHead>
              <TableHead>Health</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {profiles.map((p) => {
              const cooling = isProfileCoolingDown(p, nowSec);
              return (
                <TableRow key={p.id}>
                  <TableCell className="font-mono">{p.id}</TableCell>
                  <TableCell>{p.kind}</TableCell>
                  <TableCell>
                    <Badge>{p.approval_mode}</Badge>
                  </TableCell>
                  <TableCell className="font-mono text-muted-foreground">
                    {p.print_timeout || "default"}
                  </TableCell>
                  <TableCell>
                    <Badge variant={!p.enabled ? "default" : cooling ? "warn" : "live"}>
                      {!p.enabled ? "disabled" : cooling ? "cooldown" : "healthy"}
                    </Badge>
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      </section>

      <section className="p-4">
        <h2 className="mb-2.5 text-[13px] font-semibold">Recent Invocations ({recent.length})</h2>
        {recent.length === 0 ? (
          <p className="text-xs text-muted-foreground">No agent invocations recorded yet.</p>
        ) : (
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>Time</TableHead>
                <TableHead>Group</TableHead>
                <TableHead>Profile</TableHead>
                <TableHead>Duration</TableHead>
                <TableHead>Status</TableHead>
                <TableHead>Receipt</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {recent.map((u) => (
                <TableRow key={`${u.run_id}-${u.attempt}`}>
                  <TableCell className="font-mono text-muted-foreground">
                    {fmtTime(u.timestamp)}
                  </TableCell>
                  <TableCell>{u.group}</TableCell>
                  <TableCell className="font-mono">{u.profile_id}</TableCell>
                  <TableCell className="font-mono tabular-nums text-muted-foreground">
                    {u.duration_ms}ms
                  </TableCell>
                  <TableCell>
                    <Badge variant={u.passed ? "live" : u.rate_limited ? "warn" : "danger"}>
                      {u.passed ? "pass" : u.rate_limited ? "429" : `exit ${u.exit_code}`}
                    </Badge>
                  </TableCell>
                  <TableCell className="font-mono text-muted-foreground">
                    {u.receipt_path.split("/").pop()}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </section>
    </div>
  );
}
