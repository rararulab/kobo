import { cn } from "@/lib/utils";
import type { ReactNode } from "react";

/** A plain gray label over one white rounded card of hairline-divided rows (see DESIGN.md). */
export function Section({
  label,
  count,
  aside,
  className,
  children,
}: {
  label: string;
  count?: number;
  aside?: ReactNode;
  className?: string;
  children: ReactNode;
}) {
  return (
    <section aria-label={label}>
      <div className="mb-2 flex items-center gap-2 px-1">
        <span className="text-label font-medium text-muted-foreground">{label}</span>
        {count !== undefined ? (
          <span className="text-label tabular-nums text-faint-foreground">{count}</span>
        ) : null}
        {aside ? <span className="ml-auto text-caption text-muted-foreground">{aside}</span> : null}
      </div>
      <div
        className={cn(
          "divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)]",
          className,
        )}
      >
        {children}
      </div>
    </section>
  );
}
