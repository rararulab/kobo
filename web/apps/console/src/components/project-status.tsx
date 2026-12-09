import type { ProjectStatus } from "@/lib/overview";
import { cn } from "@/lib/utils";

/** Color only for meaning: green moving, amber waiting, muted red stuck, gray resting. */
export const STATUS_DOT: Record<ProjectStatus, string> = {
  active: "var(--state-live)",
  paused: "var(--state-warn)",
  blocked: "var(--state-danger)",
  idle: "var(--faint-foreground)",
};

export function Dot({ color, className }: { color: string; className?: string }) {
  return (
    <span
      className={cn("inline-block h-1.5 w-1.5 shrink-0 rounded-full", className)}
      style={{ background: color }}
    />
  );
}

export function ProjectInitial({ name }: { name: string }) {
  return (
    <span className="grid h-8 w-8 shrink-0 place-items-center rounded-lg bg-[var(--seg-track)] text-label font-semibold text-foreground">
      {name.slice(0, 1).toUpperCase()}
    </span>
  );
}
