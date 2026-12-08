import { MarkdownContent } from "@/components/markdown-content";
import { Button } from "@/components/ui/button";
import type { HumanGate, KoboClient, Ticket } from "@kobo/sdk";
import { formatUsd } from "@kobo/sdk";
import { useState } from "react";

/** Extra budget that lets a budget-capped ticket actually continue: what it is already over the
 *  cap, plus $10 of headroom, rounded up to $5. A flat "+$5" does nothing for a ticket $128 over. */
export function suggestedTopUpCents(ticket?: Ticket): number {
  if (!ticket) return 500;
  const over = Math.max(0, ticket.spent_cents - ticket.budget_cents);
  return Math.ceil((over + 1000) / 500) * 500;
}

const CATEGORY_LABEL: Record<string, string> = {
  billing_budget: "Over budget",
  compliance_security: "Needs your sign-off",
  research_exhausted: "Agents are stuck",
};

interface GateCardProps {
  gate: HumanGate;
  ticket?: Ticket;
  client: KoboClient;
  onResolved: (msg: string) => void;
  onOpenTicket?: (ticketId: string) => void;
  /** Inside the ticket's own page the id and title are already on screen. */
  inline?: boolean;
}

export function GateCard({
  gate,
  ticket,
  client,
  onResolved,
  onOpenTicket,
  inline = false,
}: GateCardProps) {
  const [busy, setBusy] = useState(false);
  const isBudget = gate.category === "billing_budget";
  const topUp = isBudget ? suggestedTopUpCents(ticket) : 0;

  async function resolve(approve: boolean) {
    setBusy(true);
    try {
      await client.resolveGate({
        gate_id: gate.id,
        approve,
        note: approve ? "Approved in Kobo Console" : "Cancelled in Kobo Console",
        extra_budget_cents: approve ? topUp : 0,
      });
      onResolved(approve ? `${gate.ticket_id} continues` : `${gate.ticket_id} cancelled`);
    } catch (err) {
      onResolved(`Action failed: ${err instanceof Error ? err.message : "error"}`);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="flex flex-wrap items-start justify-between gap-4 px-5 py-4">
      <div className="flex min-w-0 max-w-[72ch] flex-1 flex-col gap-1.5">
        <div className="flex items-center gap-2 text-caption text-muted-foreground">
          <span className="h-1.5 w-1.5 rounded-full bg-[var(--state-warn)]" />
          <span className="font-medium text-[var(--state-warn)]">
            {CATEGORY_LABEL[gate.category] ?? gate.category.replace(/_/g, " ")}
          </span>
          {inline ? null : <span>·</span>}
          {inline ? null : onOpenTicket ? (
            <button
              type="button"
              className="font-mono hover:text-foreground hover:underline"
              onClick={() => onOpenTicket(gate.ticket_id)}
            >
              {gate.ticket_id}
            </button>
          ) : (
            <span className="font-mono">{gate.ticket_id}</span>
          )}
        </div>
        {ticket && !inline ? (
          <div className="text-body font-medium text-foreground">{ticket.title}</div>
        ) : null}
        {isBudget && ticket ? (
          <p className="text-label text-muted-foreground">
            Spent <span className="text-foreground">{formatUsd(ticket.spent_cents)}</span> of a{" "}
            {formatUsd(ticket.budget_cents)} cap. Approving adds {formatUsd(topUp)}, so the cap
            becomes {formatUsd(ticket.budget_cents + topUp)}.
          </p>
        ) : (
          <MarkdownContent content={gate.prompt} />
        )}
      </div>
      <div className="flex shrink-0 items-center gap-2">
        <Button variant="outline" disabled={busy} onClick={() => void resolve(false)}>
          Cancel issue
        </Button>
        <Button disabled={busy} onClick={() => void resolve(true)}>
          {isBudget ? `Add ${formatUsd(topUp)} and continue` : "Approve"}
        </Button>
      </div>
    </div>
  );
}
