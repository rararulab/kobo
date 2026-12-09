import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { type ParsedRunRecord, formatDuration } from "@kobo/sdk";
import { ChevronDown, ChevronRight, Clock, Copy } from "lucide-react";
import { useState } from "react";

export function RunTimelineCard({
  run,
  defaultExpanded,
  onCopied,
}: {
  run: ParsedRunRecord;
  defaultExpanded: boolean;
  onCopied: () => void;
}) {
  const [expanded, setExpanded] = useState(defaultExpanded);
  const [tab, setTab] = useState<"stdout" | "stderr">(
    run.stderr && !run.stdout ? "stderr" : "stdout",
  );

  const ok = run.exit_code === 0;
  const failed = run.exit_code !== null && run.exit_code !== 0;

  async function copyOutput() {
    const content = [
      run.command ? `$ ${run.command}` : "",
      run.stdout ? `--- STDOUT ---\n${run.stdout}` : "",
      run.stderr ? `--- STDERR ---\n${run.stderr}` : "",
    ]
      .filter(Boolean)
      .join("\n\n");
    try {
      await navigator.clipboard.writeText(content);
      onCopied();
    } catch {
      // ignore clipboard restrictions
    }
  }

  return (
    <div className="overflow-hidden rounded-xl border-[0.5px] border-surface-border bg-surface shadow-[var(--surface-shadow)]">
      <button
        type="button"
        onClick={() => setExpanded((v) => !v)}
        className="flex w-full cursor-pointer items-center gap-2.5 px-3.5 py-2.5 text-left transition-colors duration-150 hover:bg-surface-hover/70"
      >
        {expanded ? (
          <ChevronDown className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
        ) : (
          <ChevronRight className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
        )}
        <span className="rounded-md bg-surface-raised px-1.5 py-0.5 font-mono text-micro font-medium uppercase text-foreground">
          {run.stage}
        </span>
        <span className="min-w-0 flex-1 truncate font-mono text-micro text-muted-foreground">
          {run.command || run.run_id}
        </span>
        <span className="hidden items-center gap-1 font-mono text-micro text-faint-foreground sm:inline-flex">
          <Clock className="h-3 w-3" />
          {formatDuration(run.duration_ms)}
        </span>
        <Badge variant={ok ? "live" : failed ? "danger" : "default"}>
          {run.exit_code === null ? "日志" : `退出码 ${run.exit_code}`}
        </Badge>
      </button>

      <div className="kobo-accordion" data-open={expanded ? "true" : "false"}>
        <div>
          <div className="border-t border-surface-border bg-[var(--code-bg)]">
            <div className="flex flex-wrap items-center justify-between gap-2 border-b border-surface-border/70 px-3.5 py-2">
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => setTab("stdout")}
                  className={cn(
                    "cursor-pointer rounded-md px-2 py-0.5 font-mono text-micro transition-colors",
                    tab === "stdout"
                      ? "bg-surface-selected text-foreground"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  STDOUT ({run.stdout.length}B)
                </button>
                <button
                  type="button"
                  onClick={() => setTab("stderr")}
                  className={cn(
                    "cursor-pointer rounded-md px-2 py-0.5 font-mono text-micro transition-colors",
                    tab === "stderr"
                      ? "bg-surface-selected text-foreground"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  STDERR ({run.stderr.length}B)
                </button>
              </div>
              <div className="flex items-center gap-2">
                <span className="font-mono text-micro text-faint-foreground">{run.file_name}</span>
                <Button variant="ghost" size="sm" onClick={() => void copyOutput()}>
                  <Copy className="h-3 w-3" />
                  复制
                </Button>
              </div>
            </div>

            {run.command ? (
              <div className="border-b border-surface-border/50 px-3.5 py-1.5 font-mono text-micro text-primary">
                $ {run.command}
              </div>
            ) : null}

            <pre className="scrollbar-slim m-0 max-h-80 overflow-auto whitespace-pre-wrap break-words px-3.5 py-3 font-mono text-micro leading-relaxed text-muted-foreground">
              {tab === "stdout" ? run.stdout || "（stdout 为空）" : run.stderr || "（stderr 为空）"}
            </pre>
          </div>
        </div>
      </div>
    </div>
  );
}
