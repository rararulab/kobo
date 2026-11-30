import { cn } from "@/lib/utils";
import type { TicketKind, TicketStage } from "@kobo/sdk";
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
    case "holdout_testing":
      return <FlaskConical className={cn(base, "text-[var(--pr-merged)]")} />;
    case "releasing":
      return <Rocket className={cn(base, "text-[var(--state-live)]")} />;
    case "researching":
      return <CircleDashed className={cn(base, "text-[var(--state-active)]")} />;
    case "waiting_human":
      return <PauseCircle className={cn(base, "text-[var(--state-warn)]")} />;
    case "rejected":
      return <XCircle className={cn(base, "text-[var(--state-danger)]")} />;
    default:
      return <Circle className={cn(base, "text-muted-foreground")} />;
  }
}

export function PriorityBars({ priority, className }: { priority: number; className?: string }) {
  if (priority === 0) {
    return (
      <span
        title="P0 Urgent"
        className={cn("inline-flex items-center text-[var(--state-danger)]", className)}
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
      className={cn("inline-flex h-3.5 items-end gap-[2px] px-0.5", className)}
    >
      <span
        className={cn("w-[2.5px] rounded-[1px] h-[5px]", activeBars >= 1 ? barColor : "bg-border")}
      />
      <span
        className={cn("w-[2.5px] rounded-[1px] h-[8px]", activeBars >= 2 ? barColor : "bg-border")}
      />
      <span
        className={cn("w-[2.5px] rounded-[1px] h-[11px]", activeBars >= 3 ? barColor : "bg-border")}
      />
    </span>
  );
}

const KIND_STYLES: Record<TicketKind, string> = {
  bug: "bg-[var(--state-danger-soft)] text-[var(--state-danger)] border-transparent",
  incident: "bg-[var(--state-danger-soft)] text-[var(--state-danger)] border-transparent",
  feature: "bg-[var(--state-active-soft)] text-[var(--state-active)] border-transparent",
  research: "bg-[var(--pr-merged-soft)] text-[var(--pr-merged)] border-transparent",
  bootstrap: "bg-[var(--state-warn-soft)] text-[var(--state-warn)] border-transparent",
};

export function KindPill({ kind, className }: { kind: TicketKind; className?: string }) {
  return (
    <span
      className={cn(
        "inline-flex items-center rounded-md border px-1.5 py-[1px] text-[10.5px] font-medium capitalize",
        KIND_STYLES[kind],
        className,
      )}
    >
      {kind}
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
    ? "bg-primary/20 text-primary border-primary/30"
    : key.includes("codex")
      ? "bg-[var(--state-live-soft)] text-[var(--state-live)] border-[var(--state-live)]/30"
      : key.includes("claude")
        ? "bg-[var(--state-warn-soft)] text-[var(--state-warn)] border-[var(--state-warn)]/30"
        : "bg-surface-raised text-muted-foreground border-surface-border";

  const dim =
    size === "xs"
      ? "h-4 w-4 text-[9px]"
      : size === "md"
        ? "h-8 w-8 text-xs"
        : "h-5 w-5 text-[10px]";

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
        "inline-flex shrink-0 items-center justify-center rounded-md border font-mono font-semibold",
        palette,
        dim,
      )}
    >
      {label}
    </span>
  );
}
