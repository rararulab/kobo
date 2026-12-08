import { MarkdownContent } from "@/components/markdown-content";
import { Button } from "@/components/ui/button";
import { Section } from "@/components/ui/section";
import { cn } from "@/lib/utils";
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
    <div className="flex flex-col gap-8">
      <Section label="Waiting on you" count={pending.length}>
        {pending.length === 0 ? (
          <div className="px-4 py-8 text-center text-label text-muted-foreground">
            Nothing to decide. Agents stop here only for budget, secrets, or research that ran out.
          </div>
        ) : (
          pending.map((g) => (
            <div key={g.id} className="flex flex-wrap items-start justify-between gap-4 px-5 py-4">
              <div className="flex max-w-[72ch] flex-col gap-1.5">
                <div className="flex items-center gap-2 text-caption text-muted-foreground">
                  <span className="h-1.5 w-1.5 rounded-full bg-[var(--state-warn)]" />
                  <span className="text-foreground">{g.category.replace(/_/g, " ")}</span>·
                  <span className="font-mono">{g.ticket_id}</span>·
                  <span className="font-mono">{g.id}</span>
                </div>
                <MarkdownContent content={g.prompt} />
              </div>
              <div className="flex shrink-0 items-center gap-2">
                <Button
                  variant="outline"
                  disabled={busyId === g.id}
                  onClick={() => void resolve(g.id, false, 0)}
                >
                  Reject
                </Button>
                <Button disabled={busyId === g.id} onClick={() => void resolve(g.id, true, 500)}>
                  Approve +{formatUsd(500)}
                </Button>
              </div>
            </div>
          ))
        )}
      </Section>

      {resolved.length > 0 ? (
        <Section label="Resolved" count={resolved.length}>
          {resolved.map((g) => (
            <div key={g.id} className="flex items-center gap-3 px-4 py-3">
              <span
                className={cn(
                  "h-1.5 w-1.5 shrink-0 rounded-full",
                  g.status === "approved" ? "bg-[var(--state-live)]" : "bg-[var(--state-danger)]",
                )}
              />
              <div className="min-w-0 flex-1">
                <div className="truncate text-body text-foreground">
                  {g.resolution_note || g.category}
                </div>
                <div className="text-caption text-muted-foreground">
                  {g.status} · {g.category.replace(/_/g, " ")} ·{" "}
                  <span className="font-mono">{g.ticket_id}</span> ·{" "}
                  <span className="font-mono">{g.id}</span>
                </div>
              </div>
            </div>
          ))}
        </Section>
      ) : null}
    </div>
  );
}
