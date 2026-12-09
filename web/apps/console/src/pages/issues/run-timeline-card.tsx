import { RunLine } from "@/components/run-line";
import { RunSession } from "@/components/run-session";
import { describeRun } from "@/lib/runs";
import { cn } from "@/lib/utils";
import { type KoboClient, type ParsedRunRecord, formatDuration } from "@kobo/sdk";
import { ChevronRight } from "lucide-react";
import { useState } from "react";

export function RunTimelineCard({
  run,
  client,
  defaultExpanded,
}: {
  run: ParsedRunRecord;
  client: KoboClient;
  defaultExpanded: boolean;
}) {
  const [expanded, setExpanded] = useState(defaultExpanded);
  return (
    <div className="overflow-hidden rounded-xl border-[0.5px] border-surface-border bg-surface shadow-[var(--surface-shadow)]">
      <button
        type="button"
        aria-expanded={expanded}
        onClick={() => setExpanded((v) => !v)}
        className="flex w-full cursor-pointer items-center gap-2.5 px-3.5 py-2.5 text-left text-caption text-foreground transition-colors duration-150 hover:bg-surface-hover/70"
      >
        <ChevronRight
          className={cn(
            "h-3.5 w-3.5 shrink-0 text-muted-foreground transition-transform",
            expanded && "rotate-90",
          )}
        />
        <RunLine story={describeRun(run)} className="flex-1" />
        <span className="shrink-0 text-muted-foreground">{formatDuration(run.duration_ms)}</span>
      </button>
      {expanded ? (
        <RunSession
          run={run}
          client={client}
          className="max-h-[32rem] border-t border-surface-border"
        />
      ) : null}
    </div>
  );
}
