import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { type ActiveRunRecord, formatDuration, inferRunStage } from "@kobo/sdk";
import { ArrowUpRight, Copy, Radio, Terminal } from "lucide-react";
import { useEffect, useRef, useState } from "react";

export function LiveTimer({
  startedAt,
  fallbackMs,
  className,
}: {
  startedAt: number;
  fallbackMs: number;
  className?: string;
}) {
  const [nowMs, setNowMs] = useState(() => Date.now());

  useEffect(() => {
    const id = window.setInterval(() => setNowMs(Date.now()), 1000);
    return () => window.clearInterval(id);
  }, []);

  const computed = startedAt > 0 ? Math.max(0, nowMs - startedAt * 1000) : fallbackMs;
  return (
    <span className={cn("font-mono tabular-nums", className)}>{formatDuration(computed)}</span>
  );
}

function extractTicketFromRunId(runId: string): string {
  const m = runId.match(/(?:^|[^A-Za-z0-9])([A-Z0-9]+-T\d+)(?:$|[^0-9])/);
  return m?.[1] ?? "";
}

export function lastNonEmptyLine(text: string): string {
  const lines = text.split("\n");
  for (let i = lines.length - 1; i >= 0; i--) {
    const clean = (lines[i] ?? "").trim();
    if (clean.length > 0) return clean;
  }
  return "";
}

export function LiveActivityStrip({
  activeRuns,
  onSelectTicket,
}: {
  activeRuns: ActiveRunRecord[];
  onSelectTicket: (ticketId: string) => void;
}) {
  if (activeRuns.length === 0) return null;

  return (
    <div className="kobo-enter flex flex-wrap items-center gap-2 border-b border-border bg-surface/50 px-4 py-2">
      <div className="flex items-center gap-2 text-caption font-medium text-foreground">
        <span className="relative flex h-2 w-2">
          <span className="absolute inline-flex h-full w-full animate-ping rounded-full bg-[var(--state-active)] opacity-75" />
          <span className="relative inline-flex h-2 w-2 rounded-full bg-[var(--state-active)]" />
        </span>
        <span>
          {activeRuns.length} live {activeRuns.length === 1 ? "agent" : "agents"} running
        </span>
      </div>

      <div className="flex flex-wrap items-center gap-1.5">
        {activeRuns.map((run) => {
          const tid = extractTicketFromRunId(run.run_id);
          const stage = inferRunStage(run.run_id);
          const preview = lastNonEmptyLine(run.stdout_tail || run.stderr_tail);
          return (
            <button
              key={run.run_id}
              type="button"
              onClick={() => {
                if (tid) onSelectTicket(tid);
              }}
              className="inline-flex max-w-[340px] cursor-pointer items-center gap-2 rounded-full border-[0.5px] border-surface-border bg-surface px-2.5 py-1 text-caption shadow-[var(--surface-shadow)] transition-[background-color,border-color,transform] duration-150 hover:border-foreground/15 hover:bg-surface-hover active:scale-[0.98]"
            >
              <span className="font-mono font-medium text-foreground">{tid || run.run_id}</span>
              <span className="text-micro text-[var(--state-active)]">{stage}</span>
              {preview ? (
                <span className="hidden truncate font-mono text-micro text-muted-foreground sm:inline">
                  {preview}
                </span>
              ) : null}
              <LiveTimer
                startedAt={run.started_at}
                fallbackMs={run.elapsed_ms}
                className="shrink-0 text-micro text-faint-foreground"
              />
              {tid ? <ArrowUpRight className="h-3 w-3 shrink-0 text-faint-foreground" /> : null}
            </button>
          );
        })}
      </div>
    </div>
  );
}

export function LiveRunCard({
  run,
  onCopied,
}: {
  run: ActiveRunRecord;
  onCopied: () => void;
}) {
  const [tab, setTab] = useState<"stdout" | "stderr">(
    run.stderr_tail && !run.stdout_tail ? "stderr" : "stdout",
  );
  const preRef = useRef<HTMLPreElement | null>(null);
  const activeOutput = tab === "stdout" ? run.stdout_tail : run.stderr_tail;

  useEffect(() => {
    const el = preRef.current;
    if (el && activeOutput.length >= 0) el.scrollTop = el.scrollHeight;
  }, [activeOutput]);

  async function copyLive() {
    try {
      await navigator.clipboard.writeText(activeOutput || run.command);
      onCopied();
    } catch {
      // ignore clipboard errors
    }
  }

  return (
    <div className="kobo-enter overflow-hidden rounded-xl border-[0.5px] border-[var(--state-active)]/40 bg-surface shadow-[var(--surface-shadow)]">
      <div className="kobo-shimmer-bar h-[2px] w-full bg-[var(--state-active-soft)]" />
      <div className="flex flex-wrap items-center justify-between gap-2 px-3.5 py-2.5">
        <div className="flex min-w-0 items-center gap-2">
          <span className="relative flex h-2 w-2 shrink-0">
            <span className="absolute inline-flex h-full w-full animate-ping rounded-full bg-[var(--state-active)] opacity-75" />
            <span className="relative inline-flex h-2 w-2 rounded-full bg-[var(--state-active)]" />
          </span>
          <Badge variant="active">
            <Radio className="h-3 w-3" />
            LIVE · {inferRunStage(run.run_id)}
          </Badge>
          <span className="truncate font-mono text-caption text-foreground">{run.run_id}</span>
        </div>

        <div className="flex items-center gap-2">
          <LiveTimer
            startedAt={run.started_at}
            fallbackMs={run.elapsed_ms}
            className="text-caption text-[var(--state-active)]"
          />
          <Button variant="ghost" size="sm" onClick={() => void copyLive()}>
            <Copy className="h-3 w-3" />
            Copy
          </Button>
        </div>
      </div>

      <div className="border-t border-border bg-[var(--code-bg)]">
        <div className="flex flex-wrap items-center justify-between gap-2 border-b border-border/80 px-3.5 py-1.5">
          <div className="flex items-center gap-1">
            <button
              type="button"
              onClick={() => setTab("stdout")}
              className={cn(
                "cursor-pointer rounded-md px-2 py-0.5 font-mono text-micro transition-colors duration-150",
                tab === "stdout"
                  ? "bg-surface-selected text-foreground"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              STDOUT ({run.stdout_tail.length}B)
            </button>
            <button
              type="button"
              onClick={() => setTab("stderr")}
              className={cn(
                "cursor-pointer rounded-md px-2 py-0.5 font-mono text-micro transition-colors duration-150",
                tab === "stderr"
                  ? "bg-surface-selected text-foreground"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              STDERR ({run.stderr_tail.length}B)
            </button>
          </div>
          <span className="inline-flex items-center gap-1 font-mono text-micro text-faint-foreground">
            <Terminal className="h-3 w-3" />
            Streaming every 2s
          </span>
        </div>

        {run.command ? (
          <div className="truncate border-b border-border/60 px-3.5 py-1.5 font-mono text-micro text-muted-foreground">
            $ {run.command}
          </div>
        ) : null}

        <pre
          ref={preRef}
          className="scrollbar-slim m-0 max-h-80 overflow-auto whitespace-pre-wrap break-words px-3.5 py-3 font-mono text-caption leading-relaxed text-foreground/90"
        >
          {activeOutput || "Agent process started — waiting for stdout/stderr output…"}
        </pre>
      </div>
    </div>
  );
}
