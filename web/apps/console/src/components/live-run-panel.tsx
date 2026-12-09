import { RunSession } from "@/components/run-session";
import { runWhat, runWho } from "@/lib/runs";
import { cn } from "@/lib/utils";
import { type ActiveRunRecord, type KoboClient, formatDuration } from "@kobo/sdk";
import { ArrowUpRight } from "lucide-react";
import { useEffect, useState } from "react";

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
        <span>{activeRuns.length} 个智能体正在运行</span>
      </div>

      <div className="flex flex-wrap items-center gap-1.5">
        {activeRuns.map((run) => {
          const tid = extractTicketFromRunId(run.run_id);
          const stage = runWhat(run.run_id);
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

/** A run in flight, read as it happens. */
export function LiveRunCard({ run, client }: { run: ActiveRunRecord; client: KoboClient }) {
  return (
    <div className="kobo-enter overflow-hidden rounded-2xl border border-[var(--state-active)]/40 bg-surface shadow-[var(--surface-shadow)]">
      <div className="kobo-shimmer-bar h-[2px] w-full bg-[var(--state-active-soft)]" />
      <div className="flex items-center justify-between gap-2 border-b border-surface-border px-4 py-2.5 text-caption">
        <span className="min-w-0 truncate font-medium text-foreground">
          {runWho(run.run_id) || "Kobo"} 正在{runWhat(run.run_id)}{" "}
          {extractTicketFromRunId(run.run_id)}
        </span>
        <LiveTimer
          startedAt={run.started_at}
          fallbackMs={run.elapsed_ms}
          className="shrink-0 text-[var(--state-active)]"
        />
      </div>
      <RunSession
        live
        client={client}
        className="max-h-96"
        run={{
          run_id: run.run_id,
          file_name: run.run_id,
          size_bytes: 0,
          command: run.command,
          exit_code: null,
          duration_ms: null,
          stdout: run.stdout_tail,
          stderr: run.stderr_tail,
          stage: "",
          ticket_id: "",
        }}
      />
    </div>
  );
}
