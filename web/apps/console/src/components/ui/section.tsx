import { cn } from "@/lib/utils";
import type { ReactNode } from "react";

/** Uppercase label over one rounded card of rows: the console's single list pattern. */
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
        <span className="text-caption font-semibold uppercase tracking-[0.08em] text-muted-foreground">
          {label}
        </span>
        {count !== undefined ? (
          <span className="text-caption tabular-nums text-faint-foreground">{count}</span>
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
