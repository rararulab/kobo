import { StageIcon } from "@/components/status-glyphs";
import { Badge } from "@/components/ui/badge";
import type { Progress, Requirement, RequirementState } from "@/lib/overview";
import { cn } from "@/lib/utils";
import { STAGE_LABELS, type Ticket, groupTicketsByStage } from "@kobo/sdk";
import { ChevronRight } from "lucide-react";

const CELLS = [
  ["done", "bg-foreground"],
  ["active", "bg-[var(--state-active)]"],
  ["failed", "bg-[var(--state-danger)]"],
  ["queued", "bg-[var(--queued)]"],
] as const;
/** Past this many, cells get too thin to count: each state becomes one segment. */
const MAX_CELLS = 48;

/** The production line: one cell per ticket, finished work first. */
export function TicketLine({ progress, className }: { progress: Progress; className?: string }) {
  const cells = CELLS.flatMap(([state, color]) => {
    const n = progress[state];
    if (n === 0) return [];
    return progress.total > MAX_CELLS
      ? [{ key: state, color, grow: n }]
      : Array.from({ length: n }, (_, i) => ({ key: `${state}${i}`, color, grow: 1 }));
  });
  return (
    <div aria-hidden className={cn("flex h-2 min-w-0 gap-[3px]", className)}>
      {cells.length === 0 ? <span className="flex-1 rounded-[2px] bg-[var(--seg-track)]" /> : null}
      {cells.map((c) => (
        <span
          key={c.key}
          className={cn("min-w-[3px] basis-0 rounded-[2px]", c.color)}
          style={{ flexGrow: c.grow }}
        />
      ))}
    </div>
  );
}

/** The line with "3/5" beside it. */
export function ProgressBar({ progress, className }: { progress: Progress; className?: string }) {
  const { done, total, pct } = progress;
  return (
    <div className={cn("flex items-center gap-2.5", className)}>
      <TicketLine progress={progress} className="flex-1" />
      <span className="shrink-0 text-caption tabular-nums text-muted-foreground">
        {total > 0 ? `${done}/${total} ${pct}%` : "还没有工单"}
      </span>
    </div>
  );
}

/** 已完成 / 进行中 / 排队 / 失败, the legend of the line above it. Empty states are left out. */
export function StageCounts({ progress }: { progress: Progress }) {
  const items: [string, number, string][] = [
    ["已完成", progress.done, "var(--foreground)"],
    ["进行中", progress.active, "var(--state-active)"],
    ["排队", progress.queued, "var(--queued)"],
    ["失败", progress.failed, "var(--state-danger)"],
  ];
  return (
    <span className="flex flex-wrap gap-x-4 gap-y-1 text-label text-muted-foreground">
      {items
        .filter(([, n]) => n > 0)
        .map(([label, n, color]) => (
          <span key={label} className="inline-flex items-center gap-1.5">
            <span className="h-2 w-2 rounded-[2px]" style={{ background: color }} />
            {label}
            <span className="tabular-nums text-foreground">{n}</span>
          </span>
        ))}
    </span>
  );
}

const REQ_STATE: Record<
  RequirementState,
  { label: string; variant: "default" | "active" | "live" | "danger" }
> = {
  planning: { label: "规划中", variant: "default" },
  plan_failed: { label: "规划失败", variant: "danger" },
  active: { label: "进行中", variant: "active" },
  done: { label: "已完成", variant: "live" },
  cancelled: { label: "已取消", variant: "default" },
};

function TicketRow({ t, onOpenTicket }: { t: Ticket; onOpenTicket: (id: string) => void }) {
  return (
    <button
      type="button"
      onClick={() => onOpenTicket(t.id)}
      className="flex w-full cursor-pointer items-center gap-2.5 rounded-lg px-2 py-1.5 text-left transition-colors duration-150 hover:bg-surface-hover"
    >
      <StageIcon stage={t.stage} />
      <span className="min-w-0 flex-1 truncate text-label text-foreground">{t.title}</span>
      <span className="hidden shrink-0 text-caption text-muted-foreground sm:inline">
        {STAGE_LABELS[t.stage]}
      </span>
      <span className="shrink-0 font-mono text-caption text-faint-foreground">{t.id}</span>
    </button>
  );
}

/** Tickets grouped under their stage labels, in pipeline order. */
export function TicketsByStage({
  tickets,
  onOpenTicket,
}: {
  tickets: readonly Ticket[];
  onOpenTicket: (id: string) => void;
}) {
  return (
    <div className="flex flex-col gap-2">
      {groupTicketsByStage(tickets).map((g) => (
        <div key={g.stage}>
          <div className="px-2 pb-0.5 text-micro font-medium text-faint-foreground">
            {g.label} · {g.tickets.length}
          </div>
          {g.tickets.map((t) => (
            <TicketRow key={t.id} t={t} onOpenTicket={onOpenTicket} />
          ))}
        </div>
      ))}
    </div>
  );
}

/** One 需求 as a disclosure row: state, what was asked, how far along; open it for its tickets. */
export function RequirementRow({
  req,
  onOpenTicket,
  defaultOpen = false,
}: {
  req: Requirement;
  onOpenTicket: (id: string) => void;
  defaultOpen?: boolean;
}) {
  const st = REQ_STATE[req.state];
  return (
    <details className="group" open={defaultOpen}>
      <summary className="flex cursor-pointer list-none items-center gap-2.5 px-4 py-2.5 text-label transition-colors duration-150 hover:bg-surface-hover [&::-webkit-details-marker]:hidden">
        <ChevronRight className="h-3.5 w-3.5 shrink-0 text-faint-foreground transition-transform group-open:rotate-90" />
        <Badge
          variant={st.variant}
          className="shrink-0"
          title={req.state === "plan_failed" ? req.job.result : undefined}
        >
          {st.label}
        </Badge>
        <span className="min-w-0 flex-1 truncate text-foreground">{req.title}</span>
        {req.progress.total > 0 ? (
          <span className="shrink-0 text-caption tabular-nums text-muted-foreground">
            {req.progress.done}/{req.progress.total}
          </span>
        ) : null}
      </summary>
      <div className="px-4 pb-3 pl-10">
        {req.tickets.length > 0 ? (
          <TicketsByStage tickets={req.tickets} onOpenTicket={onOpenTicket} />
        ) : (
          <p className="px-2 py-1 text-caption text-muted-foreground">
            {req.state === "plan_failed"
              ? `规划失败：${req.job.result}`
              : "规划完成后会在这里列出工单。"}
          </p>
        )}
      </div>
    </details>
  );
}
