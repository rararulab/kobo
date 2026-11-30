import { cn } from "@/lib/utils";
import type * as React from "react";

export function Input({ className, type, ...props }: React.ComponentProps<"input">) {
  return (
    <input
      type={type}
      className={cn(
        "flex h-8 w-full rounded-lg border-[0.5px] border-surface-border bg-surface px-3 py-1.5 text-label text-foreground placeholder:text-faint-foreground transition-[background-color,border-color,width] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] focus-visible:border-ring focus-visible:outline-none disabled:cursor-not-allowed disabled:opacity-50",
        className,
      )}
      {...props}
    />
  );
}
