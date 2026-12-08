import { CATEGORY_LABEL, GateCard } from "@/components/gate-card";
import { MarkdownContent } from "@/components/markdown-content";
import { Section } from "@/components/ui/section";
import { addedBudgetFromNote, formatEventTime, plainTitle } from "@/lib/console";
import { plainMessage, ticketRef } from "@/lib/plain-text";
import { cn } from "@/lib/utils";
import type { HumanGate, KoboClient, Project, Ticket } from "@kobo/sdk";
import { ChevronRight } from "lucide-react";
import { useState } from "react";

const GATE_STATUS_LABEL: Record<string, string> = {
  approved: "已批准",
  rejected: "已驳回",
};

const categoryLabel = (c: string) => CATEGORY_LABEL[c] ?? c.replace(/_/g, " ");

interface GatesViewProps {
  gates: HumanGate[];
  tickets: Ticket[];
  projects: Project[];
  client: KoboClient;
  onResolved: (msg: string) => void;
  onOpenTicket: (ticketId: string) => void;
}

export function GatesView({
  gates,
  tickets,
  projects,
  client,
  onResolved,
  onOpenTicket,
}: GatesViewProps) {
  const projectName = (id: string) => projects.find((p) => p.id === id)?.name || id;
  const pending = gates.filter((g) => g.status === "pending");
  const resolved = gates.filter((g) => g.status !== "pending");
  const [open, setOpen] = useState<Record<string, boolean>>({});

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
              projectName={projectName(g.project_id)}
              client={client}
              onResolved={onResolved}
              onOpenTicket={onOpenTicket}
            />
          ))
        )}
      </Section>

      {resolved.length > 0 ? (
        <Section label="已处理" count={resolved.length}>
          {resolved.map((g) => {
            const expanded = Boolean(open[g.id]);
            const added = addedBudgetFromNote(g.resolution_note);
            const ticket = tickets.find((t) => t.id === g.ticket_id);
            return (
              <div key={g.id}>
                <button
                  type="button"
                  aria-expanded={expanded}
                  onClick={() => setOpen((o) => ({ ...o, [g.id]: !o[g.id] }))}
                  className="flex w-full cursor-pointer items-center gap-3 px-4 py-3 text-left transition-colors duration-150 hover:bg-surface-hover"
                >
                  <span
                    className={cn(
                      "h-1.5 w-1.5 shrink-0 rounded-full",
                      g.status === "approved"
                        ? "bg-[var(--state-live)]"
                        : "bg-[var(--state-danger)]",
                    )}
                  />
                  <div className="min-w-0 flex-1">
                    <div className="truncate text-body text-foreground">
                      {ticket
                        ? plainTitle(ticket.title)
                        : plainMessage(g.resolution_note) || categoryLabel(g.category)}
                    </div>
                    <div className="text-caption text-muted-foreground">
                      {GATE_STATUS_LABEL[g.status] ?? g.status} · {categoryLabel(g.category)} ·{" "}
                      <span className="text-faint-foreground">
                        {ticket ? ticketRef(ticket) : g.ticket_id || projectName(g.project_id)}
                      </span>
                      {g.resolved_at ? ` · ${formatEventTime(g.resolved_at)}` : ""}
                    </div>
                  </div>
                  <ChevronRight
                    className={cn(
                      "h-3.5 w-3.5 shrink-0 text-faint-foreground transition-transform",
                      expanded && "rotate-90",
                    )}
                  />
                </button>
                {expanded ? (
                  <div className="flex flex-col gap-3 border-t border-surface-border/60 bg-surface/40 px-4 py-3 pl-8">
                    <dl className="grid grid-cols-[72px_1fr] gap-x-3 gap-y-1.5 text-label">
                      <dt className="text-muted-foreground">类别</dt>
                      <dd className="text-foreground">{categoryLabel(g.category)}</dd>
                      <dt className="text-muted-foreground">结果</dt>
                      <dd
                        className={
                          g.status === "approved"
                            ? "text-[var(--state-live)]"
                            : "text-[var(--state-danger)]"
                        }
                      >
                        {GATE_STATUS_LABEL[g.status] ?? g.status}
                      </dd>
                      <dt className="text-muted-foreground">处理时间</dt>
                      <dd className="tabular-nums text-foreground">
                        {g.resolved_at
                          ? new Date(g.resolved_at * 1000).toLocaleString("zh-CN", {
                              hour12: false,
                            })
                          : "—"}
                      </dd>
                      {added ? (
                        <>
                          <dt className="text-muted-foreground">追加预算</dt>
                          <dd className="tabular-nums text-foreground">{added}</dd>
                        </>
                      ) : null}
                      <dt className="text-muted-foreground">备注</dt>
                      <dd className="text-foreground [overflow-wrap:anywhere]">
                        {plainMessage(g.resolution_note) || "—"}
                      </dd>
                    </dl>
                    <div>
                      <div className="mb-1 text-caption text-muted-foreground">原始请求</div>
                      <div className="rounded-lg border-[0.5px] border-surface-border bg-surface px-3 py-2">
                        <MarkdownContent content={plainMessage(g.prompt) || "—"} />
                      </div>
                    </div>
                    {g.ticket_id ? (
                      <button
                        type="button"
                        onClick={() => onOpenTicket(g.ticket_id)}
                        className="w-fit cursor-pointer text-label text-[var(--brand)] hover:underline"
                      >
                        打开工单 {g.ticket_id} →
                      </button>
                    ) : null}
                  </div>
                ) : null}
              </div>
            );
          })}
        </Section>
      ) : null}
    </div>
  );
}
