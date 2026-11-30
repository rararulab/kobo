import { cn } from "@/lib/utils";
import { type VariantProps, cva } from "class-variance-authority";
import type * as React from "react";

const badgeVariants = cva(
  "inline-flex items-center gap-1 rounded-full border px-1.5 py-0.5 text-[11px] font-medium whitespace-nowrap",
  {
    variants: {
      variant: {
        default: "border-border text-muted-foreground bg-transparent",
        live: "border-transparent bg-[var(--state-live-soft)] text-[var(--state-live)]",
        active: "border-transparent bg-[var(--state-active-soft)] text-[var(--state-active)]",
        warn: "border-transparent bg-[var(--state-warn-soft)] text-[var(--state-warn)]",
        danger: "border-transparent bg-[var(--state-danger-soft)] text-[var(--state-danger)]",
        accent: "border-transparent bg-primary/15 text-foreground",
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
