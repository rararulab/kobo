import { type ClassValue, clsx } from "clsx";
import { extendTailwindMerge } from "tailwind-merge";

/** The type scale in index.css. Unregistered, `text-micro` reads as a colour, and any later
 *  `text-muted-foreground` silently drops it. */
const twMerge = extendTailwindMerge({
  extend: {
    theme: {
      text: ["micro", "caption", "label", "body", "title-sm", "title", "title-lg", "figure"],
    },
  },
});

export function cn(...inputs: ClassValue[]): string {
  return twMerge(clsx(inputs));
}
