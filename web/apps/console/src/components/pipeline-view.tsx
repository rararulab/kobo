import { Badge, type BadgeProps } from "@/components/ui/badge";
import { cn } from "@/lib/utils";
import {
  type Ticket,
  type TicketStage,
  groupTicketsByStage,
  isShaPinned,
  shortSha,
} from "@kobo/sdk";
import { Check } from "lucide-react";

export function stageBadgeVariant(stage: TicketStage): BadgeProps["variant"] {
  if (stage === "live") return "live";
  if (stage === "waiting_human" || stage === "holdout_testing") return "warn";
  if (stage === "rejected") return "danger";
  if (stage === "intake") return "default";
  return "active";
}

function prioClass(priority: number): string {
  if (priority === 0) return "text-[var(--state-danger)]";
  if (priority === 1) return "text-[var(--state-warn)]";
  if (priority === 2) return "text-foreground/80";
  return "text-muted-foreground";
}

interface PipelineViewProps {
  tickets: Ticket[];
  selectedTicketId: string;
  onSelectTicket: (id: string) => void;
}

export function PipelineView({ tickets, selectedTicketId, onSelectTicket }: PipelineViewProps) {
  const groups = groupTicketsByStage(tickets);

  if (groups.length === 0) {
    return (
      <div className="px-6 py-16 text-center">
        <h2 className="mb-1.5 text-sm font-semibold">Pipeline clear</h2>
        <p className="mx-auto max-w-[46ch] text-xs text-muted-foreground">
          No tickets match this filter. Press{" "}
          <kbd className="rounded border border-border px-1 font-mono text-[10px]">C</kbd> to create
          a ticket, or label a GitHub issue <code className="font-mono">kobo:auto</code> to trigger
          autonomous execution.
        </p>
      </div>
    );
  }

  return (
    <div>
      {groups.map((group) => (
        <section key={group.stage} className="border-b border-border">
          <div className="flex items-center gap-2 border-b border-border bg-sidebar px-4 py-1.5">
            <Badge variant={stageBadgeVariant(group.stage)}>{group.label}</Badge>
            <span className="font-mono text-[11px] tabular-nums text-muted-foreground">
              {group.tickets.length}
            </span>
          </div>

          <div>
            {group.tickets.map((t) => {
              const pinned = isShaPinned(t);
              return (
                <button
                  key={t.id}
                  type="button"
                  onClick={() => onSelectTicket(t.id)}
                  className={cn(
                    "grid w-full grid-cols-[24px_86px_minmax(180px,1fr)_auto_auto_auto] items-center gap-2.5 border-b border-border px-4 py-2 text-left transition-colors last:border-b-0 cursor-pointer",
                    selectedTicketId === t.id ? "bg-accent" : "hover:bg-accent/55",
                  )}
                >
                  <span
                    className={cn("font-mono text-[11px] font-semibold", prioClass(t.priority))}
                  >
                    P{t.priority}
                  </span>
                  <span className="font-mono text-xs tabular-nums text-muted-foreground">
                    {t.id}
                  </span>
                  <span className="truncate text-[13px] font-medium text-foreground">
                    {t.title}
                  </span>
                  <Badge>{t.kind}</Badge>
                  <Badge variant={pinned ? "live" : "default"} className="font-mono tabular-nums">
                    {pinned ? <Check className="h-3 w-3" /> : null}
                    {shortSha(t.candidate_sha)}
                  </Badge>
                  <span className="font-mono text-xs text-muted-foreground">{t.project_id}</span>
                </button>
              );
            })}
          </div>
        </section>
      ))}
    </div>
  );
}
