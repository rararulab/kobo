import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { type RunRecord, formatDurationMs, inferRunStage, stripAnsi } from "@kobo/sdk";
import { Copy, Terminal } from "lucide-react";

interface ReceiptsViewProps {
  runs: RunRecord[];
  search: string;
  selectedName: string;
  onSelect: (name: string) => void;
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
  onCopied,
}: ReceiptsViewProps) {
  const q = search.trim().toLowerCase();
  const visible = runs.filter(
    (r) =>
      !q ||
      r.run_id.toLowerCase().includes(q) ||
      r.file_name.toLowerCase().includes(q) ||
      r.command.toLowerCase().includes(q),
  );

  if (visible.length === 0) {
    return (
      <div className="px-6 py-16 text-center">
        <h2 className="mb-1 text-sm font-semibold">No runs recorded yet</h2>
        <p className="mx-auto max-w-[46ch] text-xs text-muted-foreground">
          Structured execution runs from sandbox steps, verifiers, and agent dispatches appear here
          automatically.
        </p>
      </div>
    );
  }

  const active =
    visible.find((r) => r.file_name === selectedName || r.run_id === selectedName) ?? visible[0];
  const activeStdout = active ? stripAnsi(active.stdout) : "";
  const activeStderr = active ? stripAnsi(active.stderr) : "";

  return (
    <div className="grid h-[calc(100vh-44px)] grid-cols-1 md:grid-cols-[300px_minmax(0,1fr)]">
      <div className="overflow-y-auto border-r border-border">
        {visible.map((r) => {
          const isSelected = active?.file_name === r.file_name;
          const passed = r.exit_code === 0;
          return (
            <button
              key={r.file_name}
              type="button"
              onClick={() => onSelect(r.file_name)}
              className={cn(
                "flex w-full flex-col gap-1 border-b border-border px-3 py-2 text-left transition-colors cursor-pointer",
                isSelected ? "bg-accent" : "hover:bg-accent/55",
              )}
            >
              <div className="flex items-center justify-between gap-2">
                <span className="truncate font-mono text-xs font-medium text-foreground">
                  {r.run_id}
                </span>
                <Badge variant={passed ? "live" : "danger"} className="shrink-0 font-mono">
                  {passed ? "exit 0" : `exit ${r.exit_code}`}
                </Badge>
              </div>
              <div className="flex items-center justify-between gap-2 text-[11px] text-muted-foreground">
                <span className="truncate font-mono">{inferRunStage(r.run_id)}</span>
                <span className="shrink-0 font-mono tabular-nums">
                  {formatDurationMs(r.duration_ms)} · {r.size_bytes}B
                </span>
              </div>
            </button>
          );
        })}
      </div>

      {active ? (
        <div className="flex flex-col overflow-hidden bg-[var(--code-bg)]">
          <div className="flex flex-col gap-2 border-b border-border bg-card px-3.5 py-2.5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex min-w-0 flex-wrap items-center gap-2">
                <span className="truncate font-mono text-xs font-semibold text-foreground">
                  {active.run_id}
                </span>
                <Badge variant="active">{inferRunStage(active.run_id)}</Badge>
                <Badge variant={active.exit_code === 0 ? "live" : "danger"} className="font-mono">
                  exit {active.exit_code}
                </Badge>
                <span className="font-mono text-[11px] tabular-nums text-muted-foreground">
                  {formatDurationMs(active.duration_ms)} ({active.duration_ms}ms) ·{" "}
                  {active.size_bytes}B
                </span>
              </div>
              <Button
                variant="ghost"
                size="sm"
                onClick={() => {
                  void navigator.clipboard?.writeText(formatRunForCopy(active)).then(onCopied);
                }}
              >
                <Copy className="h-3 w-3" />
                Copy log
              </Button>
            </div>
            <div className="flex max-h-28 items-start gap-1.5 overflow-auto rounded border border-border bg-[var(--code-bg)] px-2.5 py-1.5 font-mono text-[11.5px] text-foreground">
              <Terminal className="mt-0.5 h-3.5 w-3.5 shrink-0 text-muted-foreground" />
              <span className="whitespace-pre-wrap break-words">
                {active.command ? active.command : "(no command recorded)"}
              </span>
            </div>
          </div>

          <div className="flex-1 space-y-4 overflow-auto p-3.5">
            <section>
              <div className="mb-1.5 text-[11px] font-semibold uppercase tracking-wide text-muted-foreground">
                stdout
              </div>
              <pre className="m-0 overflow-x-auto whitespace-pre-wrap break-words rounded-md border border-border bg-card/50 p-3 font-mono text-[11.5px] leading-relaxed text-foreground">
                {activeStdout || "(empty stdout)"}
              </pre>
            </section>

            <section>
              <div
                className={cn(
                  "mb-1.5 text-[11px] font-semibold uppercase tracking-wide",
                  activeStderr ? "text-[var(--state-danger)]" : "text-muted-foreground",
                )}
              >
                stderr
              </div>
              <pre
                className={cn(
                  "m-0 overflow-x-auto whitespace-pre-wrap break-words rounded-md border p-3 font-mono text-[11.5px] leading-relaxed",
                  activeStderr
                    ? "border-[var(--state-danger)]/40 bg-[var(--state-danger-soft)] text-[var(--state-danger)]"
                    : "border-border bg-card/50 text-muted-foreground",
                )}
              >
                {activeStderr || "(empty stderr)"}
              </pre>
            </section>
          </div>
        </div>
      ) : null}
    </div>
  );
}
