import { GateCard } from "@/components/gate-card";
import { Section } from "@/components/ui/section";
import { cn } from "@/lib/utils";
import type { HumanGate, KoboClient, Ticket } from "@kobo/sdk";

interface GatesViewProps {
  gates: HumanGate[];
  tickets: Ticket[];
  client: KoboClient;
  onResolved: (msg: string) => void;
  onOpenTicket: (ticketId: string) => void;
}

export function GatesView({ gates, tickets, client, onResolved, onOpenTicket }: GatesViewProps) {
  const pending = gates.filter((g) => g.status === "pending");
  const resolved = gates.filter((g) => g.status !== "pending");

  return (
    <div className="flex flex-col gap-8">
      <Section label="Waiting on you" count={pending.length}>
        {pending.length === 0 ? (
          <div className="px-4 py-8 text-center text-label text-muted-foreground">
            Nothing to decide. Agents stop here only for budget, sign-offs, or work they are stuck
            on.
          </div>
        ) : (
          pending.map((g) => (
            <GateCard
              key={g.id}
              gate={g}
              ticket={tickets.find((t) => t.id === g.ticket_id)}
              client={client}
              onResolved={onResolved}
              onOpenTicket={onOpenTicket}
            />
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
