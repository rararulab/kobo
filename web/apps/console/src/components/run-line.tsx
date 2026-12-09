import type { RunStory } from "@/lib/runs";
import { cn } from "@/lib/utils";

const DOT: Record<RunStory["tone"], string> = {
  live: "bg-[var(--state-live)]",
  warn: "bg-[var(--state-warn)]",
  danger: "bg-[var(--state-danger)]",
  idle: "bg-faint-foreground",
};

/** "● Claude 开发，没登录，共 12 次" */
export function RunLine({
  story,
  times = 1,
  className,
}: { story: RunStory; times?: number; className?: string }) {
  return (
    <span className={cn("flex min-w-0 items-center gap-2", className)}>
      <span className={cn("h-2 w-2 shrink-0 rounded-full", DOT[story.tone])} />
      <span className="truncate">
        {[story.who, story.what].filter(Boolean).join(" ")}，
        <span className={cn(story.tone === "danger" && "text-[var(--state-danger)]")}>
          {story.outcome}
        </span>
        {times > 1 ? `，共 ${times} 次` : ""}
      </span>
    </span>
  );
}
