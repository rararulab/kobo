import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { type ParsedRunRecord, formatDuration } from "@kobo/sdk";
import { ArrowUpRight, Clock, Copy, Terminal } from "lucide-react";
import { useState } from "react";

interface ReceiptsViewProps {
  runs: ParsedRunRecord[];
  search: string;
  selectedName: string;
  onSelect: (name: string) => void;
  onSelectTicket: (ticketId: string) => void;
  onCopied: () => void;
}

function formatRunForCopy(run: RunRecord): string {
  const parts: string[] = [];
  if (run.command) parts.push(`$ ${run.command}`);
  parts.push(`exit_code=${run.exit_code} duration_ms=${run.duration_ms}`);
  const cleanStdout = stripAnsi(run.stdout);
  const cleanStderr = stripAnsi(run.stderr);
  if (cleanStdout) parts.push(`\n--- stdout ---\n${cleanStdout}`);
  if (cleanStderr) parts.push(`\n--- stderr ---\n${cleanStderr}`);
  return parts.join("\n");
}

export function ReceiptsView({
  runs,
  search,
  selectedName,
  onSelect,
  onSelectTicket,
  onCopied,
}: ReceiptsViewProps) {
  const [streamTab, setStreamTab] = useState<"stdout" | "stderr">("stdout");
  const q = search.trim().toLowerCase();
  const filtered = runs.filter(
    (r) =>
      !q ||
      r.run_id.toLowerCase().includes(q) ||
      r.ticket_id.toLowerCase().includes(q) ||
      r.stage.toLowerCase().includes(q) ||
      r.command.toLowerCase().includes(q) ||
      r.stdout.toLowerCase().includes(q),
  );

  const active = filtered.find((r) => r.file_name === selectedName) ?? filtered[0] ?? null;

  async function copyOutput() {
    if (!active) return;
    const text = streamTab === "stdout" ? active.stdout : active.stderr;
    try {
      await navigator.clipboard.writeText(text);
      onCopied();
    } catch {
      // ignore clipboard errors
    }
  }

  return (
    <div className="grid h-full min-h-0 grid-cols-1 lg:grid-cols-[320px_1fr]">
      <div className="overflow-y-auto border-b border-surface-border lg:border-b-0 lg:border-r">
        <div className="sticky top-0 z-10 flex items-center justify-between border-b border-surface-border bg-surface/80 px-3.5 py-2 backdrop-blur-xs">
          <span className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
            Execution Runs ({filtered.length})
          </span>
        </div>

        {filtered.length === 0 ? (
          <div className="px-4 py-12 text-center text-xs text-muted-foreground">
            No matching execution runs.
          </div>
        ) : (
          <div className="divide-y divide-surface-border/50">
            {filtered.map((r) => {
              const selected = active?.file_name === r.file_name;
              const ok = r.exit_code === 0;
              const failed = r.exit_code !== null && r.exit_code !== 0;

              return (
                <button
                  key={r.file_name}
                  type="button"
                  onClick={() => {
                    onSelect(r.file_name);
                    if (r.stderr && !r.stdout) setStreamTab("stderr");
                    else setStreamTab("stdout");
                  }}
                  className={cn(
                    "flex w-full cursor-pointer flex-col gap-1.5 px-3.5 py-2.5 text-left transition-colors hover:bg-surface-hover",
                    selected && "bg-surface-selected",
                  )}
                >
                  <div className="flex items-center justify-between gap-2">
                    <div className="flex min-w-0 items-center gap-1.5">
                      <span
                        className={cn(
                          "h-2 w-2 shrink-0 rounded-full",
                          ok
                            ? "bg-[var(--state-live)]"
                            : failed
                              ? "bg-[var(--state-danger)]"
                              : "bg-faint-foreground",
                        )}
                      />
                      <span className="rounded bg-surface-raised px-1.5 py-[1px] font-mono text-[10px] font-medium uppercase text-foreground">
                        {r.stage}
                      </span>
                      {r.ticket_id ? (
                        <span className="font-mono text-[11px] text-primary">{r.ticket_id}</span>
                      ) : null}
                    </div>
                    <span className="shrink-0 font-mono text-[10.5px] text-faint-foreground">
                      {formatDuration(r.duration_ms)}
                    </span>
                  </div>
                  <div className="truncate font-mono text-[11px] text-muted-foreground">
                    {r.command || r.run_id}
                  </div>
                </button>
              );
            })}
          </div>
        )}
      </div>

      <div className="flex min-h-0 flex-col bg-[var(--code-bg)]">
        {active ? (
          <>
            <div className="flex flex-wrap items-center justify-between gap-2 border-b border-surface-border bg-surface/70 px-4 py-2.5">
              <div className="flex min-w-0 items-center gap-2">
                <Terminal className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
                <span className="truncate font-mono text-xs font-medium text-foreground">
                  {active.run_id}
                </span>
                <Badge
                  variant={
                    active.exit_code === 0
                      ? "live"
                      : active.exit_code !== null
                        ? "danger"
                        : "default"
                  }
                >
                  {active.exit_code === null ? "RAW" : `EXIT ${active.exit_code}`}
                </Badge>
                <span className="inline-flex items-center gap-1 font-mono text-[11px] text-faint-foreground">
                  <Clock className="h-3 w-3" />
                  {formatDuration(active.duration_ms)}
                </span>
              </div>

              <div className="flex items-center gap-2">
                {active.ticket_id ? (
                  <Button
                    variant="ghost"
                    size="sm"
                    onClick={() => onSelectTicket(active.ticket_id)}
                  >
                    Open {active.ticket_id}
                    <ArrowUpRight className="h-3 w-3" />
                  </Button>
                ) : null}
                <Button variant="secondary" size="sm" onClick={() => void copyOutput()}>
                  <Copy className="h-3 w-3" />
                  Copy
                </Button>
              </div>
            </div>

            {active.command ? (
              <div className="border-b border-surface-border/70 px-4 py-2 font-mono text-[11.5px] text-primary">
                $ {active.command}
              </div>
            ) : null}

            <div className="flex items-center gap-1 border-b border-surface-border/60 px-4 py-1.5">
              <button
                type="button"
                onClick={() => setStreamTab("stdout")}
                className={cn(
                  "cursor-pointer rounded-md px-2.5 py-1 font-mono text-[11px] transition-colors",
                  streamTab === "stdout"
                    ? "bg-surface-selected text-foreground"
                    : "text-muted-foreground hover:text-foreground",
                )}
              >
                STDOUT ({active.stdout.length} chars)
              </button>
              <button
                type="button"
                onClick={() => setStreamTab("stderr")}
                className={cn(
                  "cursor-pointer rounded-md px-2.5 py-1 font-mono text-[11px] transition-colors",
                  streamTab === "stderr"
                    ? "bg-surface-selected text-foreground"
                    : "text-muted-foreground hover:text-foreground",
                )}
              >
                STDERR ({active.stderr.length} chars)
              </button>
            </div>

            <pre className="m-0 flex-1 overflow-auto whitespace-pre-wrap break-words p-4 font-mono text-[12px] leading-relaxed text-foreground/90">
              {streamTab === "stdout"
                ? active.stdout || "(no stdout output)"
                : active.stderr || "(no stderr output)"}
            </pre>
          </>
        ) : (
          <div className="grid flex-1 place-items-center p-8 text-xs text-muted-foreground">
            Select an execution run to inspect parsed stdout/stderr output.
          </div>
        )}
      </div>
    </div>
  );
}
