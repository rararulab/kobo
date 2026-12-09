import { cn } from "@/lib/utils";
import { Slot } from "@radix-ui/react-slot";
import { type VariantProps, cva } from "class-variance-authority";
import type * as React from "react";

const buttonVariants = cva(
  "inline-flex cursor-pointer items-center justify-center gap-1.5 whitespace-nowrap rounded-lg text-label font-medium transition-[background-color,border-color,color,transform] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] active:scale-[0.97] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:pointer-events-none disabled:opacity-45",
  {
    variants: {
      variant: {
        default:
          "bg-primary text-primary-foreground shadow-[var(--surface-shadow)] hover:bg-primary/90",
        destructive:
          "bg-[var(--state-danger-soft)] text-[var(--state-danger)] hover:bg-[var(--state-danger)]/20",
        outline:
          "border-[0.5px] border-surface-border bg-surface text-foreground shadow-[var(--surface-shadow)] hover:bg-surface-hover",
        secondary: "bg-secondary text-secondary-foreground hover:bg-surface-hover",
        ghost: "text-muted-foreground hover:bg-surface-hover hover:text-foreground",
      },
      size: {
        default: "h-8 px-3 pointer-coarse:h-11 pointer-coarse:px-4",
        sm: "h-7 pointer-coarse:h-9 rounded-md px-2.5 text-caption",
        icon: "h-8 w-8 p-0 pointer-coarse:size-11",
      },
    },
    defaultVariants: {
      variant: "default",
      size: "default",
    },
  },
);

export interface ButtonProps
  extends React.ButtonHTMLAttributes<HTMLButtonElement>,
    VariantProps<typeof buttonVariants> {
  asChild?: boolean;
}

export function Button({ className, variant, size, asChild = false, ...props }: ButtonProps) {
  const Comp = asChild ? Slot : "button";
  return <Comp className={cn(buttonVariants({ variant, size, className }))} {...props} />;
}
