import { cn } from "@/lib/utils";

/** Simple brand marks (no icon dependency): the only color on the 智能体 page besides status dots. */
export function BrandIcon({ brand, className }: { brand: string; className?: string }) {
  const b = brand.toLowerCase();
  const box = cn("h-8 w-8 shrink-0", className);
  if (b.includes("claude") || b.includes("anthropic")) {
    return (
      <svg viewBox="0 0 32 32" className={box} aria-hidden="true">
        <g stroke="#D97757" strokeWidth="2.6" strokeLinecap="round">
          {[0, 30, 60, 90, 120, 150].map((deg) => (
            <line key={deg} x1="16" y1="5" x2="16" y2="27" transform={`rotate(${deg} 16 16)`} />
          ))}
        </g>
      </svg>
    );
  }
  if (b.includes("codex") || b.includes("openai") || b.includes("chatgpt")) {
    return (
      <svg viewBox="0 0 32 32" className={box} aria-hidden="true">
        <g fill="none" stroke="currentColor" strokeWidth="2" className="text-foreground">
          {[0, 60, 120].map((deg) => (
            <ellipse
              key={deg}
              cx="16"
              cy="16"
              rx="11"
              ry="5.5"
              transform={`rotate(${deg} 16 16)`}
            />
          ))}
        </g>
      </svg>
    );
  }
  if (b.includes("gemini")) {
    return (
      <svg viewBox="0 0 32 32" className={box} aria-hidden="true">
        <path
          d="M16 3c.9 6.6 6.4 12.1 13 13-6.6.9-12.1 6.4-13 13-.9-6.6-6.4-12.1-13-13 6.6-.9 12.1-6.4 13-13Z"
          fill="#4E7CF6"
        />
      </svg>
    );
  }
  if (b.includes("agy") || b.includes("antigravity")) {
    return (
      <svg viewBox="0 0 32 32" className={box} aria-hidden="true">
        <path
          d="M5 27 C9 12 12 5 16 5 S23 12 27 27"
          fill="none"
          stroke="#3B82F6"
          strokeWidth="3.4"
          strokeLinecap="round"
        />
      </svg>
    );
  }
  return (
    <span
      className={cn(
        box,
        "inline-flex items-center justify-center rounded-lg bg-muted font-mono text-caption font-semibold text-muted-foreground",
      )}
      aria-hidden="true"
    >
      {brand.slice(0, 2).toUpperCase()}
    </span>
  );
}

/** Kobo's own mark: 工 with a lamp in it, for dark grounds. */
export function BrandMark({ className }: { className?: string }) {
  return (
    <svg viewBox="0 0 9.5 8" aria-hidden="true" className={className}>
      <path fill="#fff" d="M1 0h7.5v1.5H5.5v5h4V8H0V6.5h4v-5H1z" />
      <path fill="#ffc533" d="M4.3 3.55h.9v.9h-.9z" />
    </svg>
  );
}
