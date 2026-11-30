import { stageBadgeVariant } from "@/components/pipeline-view";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import {
  PIPELINE_STEPS,
  type ReceiptSummary,
  STAGE_LABELS,
  type Ticket,
  isShaPinned,
} from "@kobo/sdk";
import { Check, X } from "lucide-react";

interface TicketInspectorProps {
  ticket: Ticket | null;
  receipts: ReceiptSummary[];
  onClose: () => void;
}

export function TicketInspector({ ticket, receipts, onClose }: TicketInspectorProps) {
  if (!ticket) return null;
  const curIdx = PIPELINE_STEPS.indexOf(ticket.stage);
  const pinned = isShaPinned(ticket);
  const latestReceipt = receipts.find((r) => r.name.includes(ticket.id));

  return (
    <aside
      aria-label="Ticket inspector"
      className="flex h-full w-[440px] shrink-0 flex-col border-l border-border bg-sidebar max-lg:fixed max-lg:inset-y-0 max-lg:right-0 max-lg:z-20 max-lg:w-[min(440px,94vw)]"
    >
      <div className="flex h-11 shrink-0 items-center justify-between border-b border-border px-3.5">
        <div className="flex items-center gap-2">
          <span className="font-mono text-xs text-muted-foreground">{ticket.id}</span>
          <Badge variant={stageBadgeVariant(ticket.stage)}>{STAGE_LABELS[ticket.stage]}</Badge>
          {pinned ? (
            <Badge variant="live">
              <Check className="h-3 w-3" />
              SHA pinned
            </Badge>
          ) : null}
        </div>
        <Button variant="ghost" size="icon" onClick={onClose} aria-label="Close inspector">
          <X className="h-4 w-4" />
        </Button>
      </div>

      <div className="flex flex-1 flex-col gap-4 overflow-y-auto p-3.5">
        <h2 className="text-[15px] font-semibold leading-snug">{ticket.title}</h2>

        <div className="flex flex-wrap gap-1">
          {PIPELINE_STEPS.map((step, idx) => (
            <span
              key={step}
              className={cn(
                "rounded border px-1.5 py-0.5 text-[11px]",
                step === ticket.stage
                  ? "border-primary bg-primary/15 font-medium text-foreground"
                  : curIdx > idx
                    ? "border-transparent bg-[var(--state-live-soft)] text-[var(--state-live)]"
                    : "border-border text-muted-foreground",
              )}
            >
              {STAGE_LABELS[step]}
            </span>
          ))}
        </div>

        <div className="grid grid-cols-[112px_1fr] gap-x-2.5 gap-y-1.5 rounded-md border border-border bg-card p-2.5 text-xs">
          <span className="text-muted-foreground">Project</span>
          <span className="font-mono">{ticket.project_id}</span>
          <span className="text-muted-foreground">Kind / Priority</span>
          <span className="font-mono">
            {ticket.kind} · P{ticket.priority}
          </span>
          <span className="text-muted-foreground">Retries</span>
          <span className="font-mono">
            verify {ticket.verify_retries} · research {ticket.research_rounds}
          </span>
          <span className="text-muted-foreground">Budget</span>
          <span className="font-mono tabular-nums">
            {ticket.spent_cents} / {ticket.budget_cents}c
          </span>
          <span className="text-muted-foreground">Candidate SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.candidate_sha || "—"}</span>
          <span className="text-muted-foreground">Verified SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.verified_sha || "—"}</span>
          <span className="text-muted-foreground">Reviewed SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.reviewed_sha || "—"}</span>
          <span className="text-muted-foreground">Holdout SHA</span>
          <span className="break-all font-mono text-[11.5px]">{ticket.holdout_sha || "—"}</span>
        </div>

        <div>
          <div className="mb-1.5 text-[11px] font-medium text-muted-foreground">Brief</div>
          <p className="max-w-[65ch] whitespace-pre-wrap text-xs text-muted-foreground">
            {ticket.brief || "No brief provided."}
          </p>
        </div>

        {latestReceipt ? (
          <div>
            <div className="mb-1.5 text-[11px] font-medium text-muted-foreground">
              Latest Receipt ({latestReceipt.name})
            </div>
            <pre className="m-0 max-h-60 overflow-auto whitespace-pre-wrap break-words rounded-md border border-border bg-[var(--code-bg)] p-2.5 font-mono text-[11px] text-muted-foreground">
              {latestReceipt.tail}
            </pre>
          </div>
        ) : null}
      </div>
    </aside>
  );
}
