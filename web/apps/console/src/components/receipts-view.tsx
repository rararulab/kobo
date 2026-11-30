import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import type { ReceiptSummary } from "@kobo/sdk";
import { Copy } from "lucide-react";

interface ReceiptsViewProps {
  receipts: ReceiptSummary[];
  search: string;
  selectedName: string;
  onSelect: (name: string) => void;
  onCopied: () => void;
}

export function ReceiptsView({
  receipts,
  search,
  selectedName,
  onSelect,
  onCopied,
}: ReceiptsViewProps) {
  const q = search.trim().toLowerCase();
  const visible = receipts.filter((r) => !q || r.name.toLowerCase().includes(q));

  if (visible.length === 0) {
    return (
      <div className="px-6 py-16 text-center">
        <h2 className="mb-1 text-sm font-semibold">No receipts yet</h2>
        <p className="mx-auto max-w-[46ch] text-xs text-muted-foreground">
          Execution receipts from sandbox runs, verifiers, and agent dispatches appear here
          automatically.
        </p>
      </div>
    );
  }

  const active = visible.find((r) => r.name === selectedName) ?? visible[0];

  return (
    <div className="grid h-[calc(100vh-44px)] grid-cols-1 md:grid-cols-[280px_minmax(0,1fr)]">
      <div className="overflow-y-auto border-r border-border">
        {visible.map((r) => (
          <button
            key={r.name}
            type="button"
            onClick={() => onSelect(r.name)}
            className={cn(
              "flex w-full items-center justify-between gap-2 border-b border-border px-3 py-2 text-left transition-colors cursor-pointer",
              active?.name === r.name ? "bg-accent" : "hover:bg-accent/55",
            )}
          >
            <span className="truncate font-mono text-xs">{r.name}</span>
            <span className="shrink-0 font-mono text-[11px] tabular-nums text-muted-foreground">
              {r.size_bytes}B
            </span>
          </button>
        ))}
      </div>

      <div className="flex flex-col overflow-hidden bg-[var(--code-bg)]">
        <div className="flex items-center justify-between border-b border-border bg-card px-3.5 py-2">
          <span className="font-mono text-xs text-muted-foreground">
            {active?.name} ({active?.size_bytes ?? 0} bytes)
          </span>
          <Button
            variant="ghost"
            size="sm"
            onClick={() => {
              if (!active) return;
              void navigator.clipboard?.writeText(active.tail).then(onCopied);
            }}
          >
            <Copy className="h-3 w-3" />
            Copy log
          </Button>
        </div>
        <pre className="m-0 flex-1 overflow-auto whitespace-pre-wrap break-words p-3.5 font-mono text-[11.5px] leading-relaxed text-muted-foreground">
          {active?.tail || "(empty receipt)"}
        </pre>
      </div>
    </div>
  );
}
