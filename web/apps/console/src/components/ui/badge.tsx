import { cn } from "@/lib/utils";
import { type VariantProps, cva } from "class-variance-authority";
import type * as React from "react";

const badgeVariants = cva(
  "inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-micro font-medium whitespace-nowrap tabular-nums",
  {
    variants: {
      variant: {
        default: "bg-muted/70 text-muted-foreground",
        live: "bg-[var(--state-live-soft)] text-[var(--state-live)]",
        active: "bg-[var(--state-active-soft)] text-[var(--state-active)]",
        warn: "bg-[var(--state-warn-soft)] text-[var(--state-warn)]",
        danger: "bg-[var(--state-danger-soft)] text-[var(--state-danger)]",
        accent: "bg-surface-selected text-foreground",
      },
    },
    defaultVariants: {
      variant: "default",
    },
  },
);

export interface BadgeProps
  extends React.HTMLAttributes<HTMLSpanElement>,
    VariantProps<typeof badgeVariants> {}

export function Badge({ className, variant, ...props }: BadgeProps) {
  return <span className={cn(badgeVariants({ variant, className }))} {...props} />;
}
