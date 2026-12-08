import { MarkdownContent } from "@/components/markdown-content";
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
import { formatUsd } from "@kobo/sdk";
import type { HumanGate, KoboClient } from "@kobo/sdk";
import { useState } from "react";

interface GatesViewProps {
  gates: HumanGate[];
  client: KoboClient;
  onResolved: (msg: string) => void;
}

export function GatesView({ gates, client, onResolved }: GatesViewProps) {
  const [busyId, setBusyId] = useState("");
  const pending = gates.filter((g) => g.status === "pending");
  const resolved = gates.filter((g) => g.status !== "pending");

  async function resolve(gateId: string, approve: boolean, extraBudget: number) {
    setBusyId(gateId);
    try {
      await client.resolveGate({
        gate_id: gateId,
        approve,
        note: approve ? "Approved in Kobo Console" : "Rejected in Kobo Console",
        extra_budget_cents: extraBudget,
      });
      onResolved(`Gate ${gateId} ${approve ? "approved" : "rejected"}`);
    } catch (err) {
      onResolved(`Gate action failed: ${err instanceof Error ? err.message : "error"}`);
    } finally {
      setBusyId("");
    }
  }

  return (
    <div>
      {pending.length === 0 ? (
        <div className="border-b border-border px-6 py-12 text-center">
          <h2 className="mb-1 text-sm font-semibold">No pending founder decisions</h2>
          <p className="mx-auto max-w-[46ch] text-xs text-muted-foreground">
            Autonomous agents pause here only for billing approval, secret authorization, or
            exhausted research budgets.
          </p>
        </div>
      ) : (
        pending.map((g) => (
          <div
            key={g.id}
            className="flex flex-wrap items-start justify-between gap-4 border-b border-border px-4 py-3"
          >
            <div className="flex max-w-[68ch] flex-col gap-1">
              <div className="flex items-center gap-2">
                <Badge variant="warn">{g.category}</Badge>
                <span className="font-mono text-xs text-muted-foreground">
                  {g.id} · {g.project_id}/{g.ticket_id}
                </span>
              </div>
              <MarkdownContent content={g.prompt} />
            </div>
            <div className="flex shrink-0 items-center gap-2">
              <Button disabled={busyId === g.id} onClick={() => void resolve(g.id, true, 500)}>
                Approve (+{formatUsd(500)})
              </Button>
              <Button
                variant="destructive"
                disabled={busyId === g.id}
                onClick={() => void resolve(g.id, false, 0)}
              >
                Reject
              </Button>
            </div>
          </div>
        ))
      )}

      {resolved.length > 0 ? (
        <div className="p-4">
          <h2 className="mb-2.5 text-[13px] font-semibold">Resolved Gates ({resolved.length})</h2>
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>ID</TableHead>
                <TableHead>Category</TableHead>
                <TableHead>Ticket</TableHead>
                <TableHead>Status</TableHead>
                <TableHead>Note</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {resolved.map((g) => (
                <TableRow key={g.id}>
                  <TableCell className="font-mono text-muted-foreground">{g.id}</TableCell>
                  <TableCell>{g.category}</TableCell>
                  <TableCell className="font-mono text-muted-foreground">{g.ticket_id}</TableCell>
                  <TableCell>
                    <Badge variant={g.status === "approved" ? "live" : "danger"}>{g.status}</Badge>
                  </TableCell>
                  <TableCell>{g.resolution_note}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </div>
      ) : null}
    </div>
  );
}
