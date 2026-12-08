import { CATEGORY_LABEL, GateCard } from "@/components/gate-card";
import { Section } from "@/components/ui/section";
import { cn } from "@/lib/utils";
import type { HumanGate, KoboClient, Ticket } from "@kobo/sdk";

const GATE_STATUS_LABEL: Record<string, string> = {
  approved: "已批准",
  rejected: "已取消",
};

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
      <Section label="等你处理" count={pending.length}>
        {pending.length === 0 ? (
          <div className="px-4 py-8 text-center text-label text-muted-foreground">
            没有需要你决定的事。只有预算、需要你确认的事项，或智能体卡住的工作才会停在这里。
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
        <Section label="已处理" count={resolved.length}>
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
                  {g.resolution_note || (CATEGORY_LABEL[g.category] ?? g.category)}
                </div>
                <div className="text-caption text-muted-foreground">
                  {GATE_STATUS_LABEL[g.status] ?? g.status} ·{" "}
                  {CATEGORY_LABEL[g.category] ?? g.category.replace(/_/g, " ")} ·{" "}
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
