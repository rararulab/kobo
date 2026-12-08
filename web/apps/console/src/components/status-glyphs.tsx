import { Badge } from "@/components/ui/badge";
import { isOverBudget, isSpinning } from "@/lib/console";
import { cn } from "@/lib/utils";
import type { Project, Ticket, TicketKind, TicketStage } from "@kobo/sdk";
import {
  AlertCircle,
  CheckCircle2,
  Circle,
  CircleDashed,
  CircleDot,
  Clock,
  FlaskConical,
  PauseCircle,
  Rocket,
  ShieldCheck,
  XCircle,
} from "lucide-react";

export function StageIcon({ stage, className }: { stage: TicketStage; className?: string }) {
  const base = cn("h-3.5 w-3.5 shrink-0", className);
  switch (stage) {
    case "live":
      return <CheckCircle2 className={cn(base, "text-[var(--state-live)]")} />;
    case "implementing":
      return <CircleDot className={cn(base, "text-[var(--state-active)]")} />;
    case "verifying":
      return <Clock className={cn(base, "text-[var(--state-active)]")} />;
    case "reviewing":
      return <ShieldCheck className={cn(base, "text-[var(--pr-merged)]")} />;
    case "holdout":
      return <FlaskConical className={cn(base, "text-[var(--pr-merged)]")} />;
    case "releasing":
      return <Rocket className={cn(base, "text-[var(--state-live)]")} />;
    case "researching":
      return <CircleDashed className={cn(base, "text-[var(--state-active)]")} />;
    case "waiting_human":
      return <PauseCircle className={cn(base, "text-[var(--state-warn)]")} />;
    case "failed":
    case "cancelled":
      return <XCircle className={cn(base, "text-[var(--state-danger)]")} />;
    default:
      return <Circle className={cn(base, "text-faint-foreground")} />;
  }
}

export function PriorityBars({ priority, className }: { priority: number; className?: string }) {
  if (priority === 0) {
    return (
      <span
        title="P0 紧急"
        className={cn(
          "inline-flex size-4 items-center justify-center text-[var(--state-danger)]",
          className,
        )}
      >
        <AlertCircle className="h-3.5 w-3.5" />
      </span>
    );
  }
  const activeBars = priority === 1 ? 3 : priority === 2 ? 2 : 1;
  const barColor =
    priority === 1
      ? "bg-[var(--state-warn)]"
      : priority === 2
        ? "bg-muted-foreground"
        : "bg-faint-foreground";

  return (
    <span
      title={`P${priority}`}
      className={cn("inline-flex size-4 items-end justify-center gap-[1.5px] pb-[2px]", className)}
    >
      <span
        className={cn("h-[4px] w-[2px] rounded-[1px]", activeBars >= 1 ? barColor : "bg-border")}
      />
      <span
        className={cn("h-[7px] w-[2px] rounded-[1px]", activeBars >= 2 ? barColor : "bg-border")}
      />
      <span
        className={cn("h-[10px] w-[2px] rounded-[1px]", activeBars >= 3 ? barColor : "bg-border")}
      />
    </span>
  );
}

const KIND_DOT_COLORS: Record<TicketKind, string> = {
  bug: "bg-[var(--state-danger)]",
  incident: "bg-[var(--state-danger)]",
  feature: "bg-[var(--state-active)]",
  research: "bg-[var(--pr-merged)]",
  maintenance: "bg-faint-foreground",
  bootstrap: "bg-[var(--state-warn)]",
};

const KIND_LABELS: Record<TicketKind, string> = {
  bug: "缺陷",
  incident: "事故",
  feature: "功能",
  research: "调研",
  maintenance: "维护",
  bootstrap: "自举",
};

export function KindPill({ kind, className }: { kind: TicketKind; className?: string }) {
  return (
    <span
      className={cn(
        "inline-flex items-center gap-1.5 rounded-full bg-muted/65 px-2 py-0.5 text-micro font-medium capitalize text-muted-foreground",
        className,
      )}
    >
      <span className={cn("h-1.5 w-1.5 shrink-0 rounded-full", KIND_DOT_COLORS[kind])} />
      {KIND_LABELS[kind] ?? kind}
    </span>
  );
}

export function AgentAvatar({
  name,
  kind,
  size = "sm",
}: {
  name: string;
  kind?: string;
  size?: "xs" | "sm" | "md";
}) {
  const key = (kind || name).toLowerCase();
  const palette = key.includes("agy")
    ? "bg-surface-raised text-foreground"
    : key.includes("codex")
      ? "bg-[var(--state-live-soft)] text-[var(--state-live)]"
      : key.includes("claude")
        ? "bg-[var(--state-warn-soft)] text-[var(--state-warn)]"
        : "bg-muted text-muted-foreground";

  const dim =
    size === "xs"
      ? "h-4 w-4 text-[9px] rounded-full"
      : size === "md"
        ? "h-8 w-8 text-caption rounded-lg"
        : "h-5 w-5 text-[10px] rounded-full";

  const label = key.includes("agy")
    ? "AG"
    : key.includes("codex")
      ? "CX"
      : key.includes("claude")
        ? "CL"
        : name.slice(0, 2).toUpperCase() || "KB";

  return (
    <span
      title={name}
      className={cn(
        "inline-flex shrink-0 items-center justify-center font-mono font-semibold ring-1 ring-inset ring-[var(--image-outline)]",
        palette,
        dim,
      )}
    >
      {label}
    </span>
  );
}

/** Red "超支" when spend passed the budget; "空转" when research rounds passed the project cap. */
export function TicketFlags({ ticket, project }: { ticket: Ticket; project?: Project }) {
  const over = isOverBudget(ticket);
  const spinning = isSpinning(ticket, project);
  if (!over && !spinning) return null;
  return (
    <>
      {over ? (
        <Badge variant="danger" className="shrink-0" title="花费已超过预算">
          超支
        </Badge>
      ) : null}
      {spinning ? (
        <Badge variant="warn" className="shrink-0" title={`已调研 ${ticket.research_rounds} 轮`}>
          空转
        </Badge>
      ) : null}
    </>
  );
}
