import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { type ParsedRunRecord, STAGE_LABELS, type TicketStage, formatDuration } from "@kobo/sdk";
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
    <div className="grid h-[calc(100vh-11rem)] min-h-[420px] grid-cols-1 overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)] lg:grid-cols-[320px_1fr]">
      <div className="overflow-y-auto border-b border-surface-border lg:border-b-0 lg:border-r">
        <div className="sticky top-0 z-10 flex items-center justify-between border-b border-surface-border bg-surface/80 px-3.5 py-2 backdrop-blur-xs">
          <span className="text-label font-medium text-muted-foreground">
            运行记录（{filtered.length}）
          </span>
        </div>

        {filtered.length === 0 ? (
          <div className="px-4 py-12 text-center text-caption text-muted-foreground">
            没有匹配的运行记录。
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
                      <span className="rounded bg-surface-raised px-1.5 py-[1px] font-mono text-micro font-medium uppercase text-foreground">
                        {STAGE_LABELS[r.stage as TicketStage] ?? r.stage}
                      </span>
                      {r.ticket_id ? (
                        <span className="font-mono text-micro text-primary">{r.ticket_id}</span>
                      ) : null}
                    </div>
                    <span className="shrink-0 font-mono text-micro text-faint-foreground">
                      {formatDuration(r.duration_ms)}
                    </span>
                  </div>
                  <div className="truncate font-mono text-micro text-muted-foreground">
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
                <span className="truncate font-mono text-caption font-medium text-foreground">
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
                  {active.exit_code === null ? "原始" : `退出码 ${active.exit_code}`}
                </Badge>
                <span className="inline-flex items-center gap-1 font-mono text-micro text-faint-foreground">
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
                    打开 {active.ticket_id}
                    <ArrowUpRight className="h-3 w-3" />
                  </Button>
                ) : null}
                <Button variant="secondary" size="sm" onClick={() => void copyOutput()}>
                  <Copy className="h-3 w-3" />
                  复制
                </Button>
              </div>
            </div>

            {active.command ? (
              <div className="border-b border-surface-border/70 px-4 py-2 font-mono text-micro text-primary">
                $ {active.command}
              </div>
            ) : null}

            <div className="flex items-center gap-1 border-b border-surface-border/60 px-4 py-1.5">
              <button
                type="button"
                onClick={() => setStreamTab("stdout")}
                className={cn(
                  "cursor-pointer rounded-md px-2.5 py-1 font-mono text-micro transition-colors",
                  streamTab === "stdout"
                    ? "bg-surface-selected text-foreground"
                    : "text-muted-foreground hover:text-foreground",
                )}
              >
                STDOUT（{active.stdout.length} 字符）
              </button>
              <button
                type="button"
                onClick={() => setStreamTab("stderr")}
                className={cn(
                  "cursor-pointer rounded-md px-2.5 py-1 font-mono text-micro transition-colors",
                  streamTab === "stderr"
                    ? "bg-surface-selected text-foreground"
                    : "text-muted-foreground hover:text-foreground",
                )}
              >
                STDERR（{active.stderr.length} 字符）
              </button>
            </div>

            <pre className="m-0 flex-1 overflow-auto whitespace-pre-wrap break-words p-4 font-mono text-caption leading-relaxed text-foreground/90">
              {streamTab === "stdout"
                ? active.stdout || "（无 stdout 输出）"
                : active.stderr || "（无 stderr 输出）"}
            </pre>
          </>
        ) : (
          <div className="grid flex-1 place-items-center p-8 text-caption text-muted-foreground">
            选择一条运行记录，查看解析后的 stdout/stderr 输出。
          </div>
        )}
      </div>
    </div>
  );
}
