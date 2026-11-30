/**
 * Platform-neutral Kobo OKLCH Design Tokens (Linear-inspired precision palette).
 * Shared across Web (Tailwind v4 + shadcn/ui), Desktop (Tauri), and Mobile (React Native / Capacitor).
 */
export const koboTokens = {
  dark: {
    background: "oklch(0.145 0.008 262)",
    sidebar: "oklch(0.125 0.008 262)",
    card: "oklch(0.172 0.009 262)",
    popover: "oklch(0.185 0.01 262)",
    secondary: "oklch(0.205 0.011 262)",
    muted: "oklch(0.205 0.011 262)",
    accent: "oklch(0.232 0.014 262)",
    border: "oklch(0.245 0.011 262)",
    input: "oklch(0.265 0.012 262)",
    foreground: "oklch(0.945 0.006 262)",
    mutedForeground: "oklch(0.65 0.012 262)",
    primary: "oklch(0.66 0.16 264)",
    primaryForeground: "oklch(0.99 0 0)",
    destructive: "oklch(0.68 0.19 22)",
    live: "oklch(0.72 0.15 152)",
    active: "oklch(0.71 0.14 245)",
    warn: "oklch(0.79 0.14 76)",
  },
  light: {
    background: "oklch(0.985 0.003 262)",
    sidebar: "oklch(0.958 0.005 262)",
    card: "oklch(1 0 0)",
    popover: "oklch(1 0 0)",
    secondary: "oklch(0.955 0.006 262)",
    muted: "oklch(0.955 0.006 262)",
    accent: "oklch(0.935 0.009 262)",
    border: "oklch(0.89 0.008 262)",
    input: "oklch(0.87 0.009 262)",
    foreground: "oklch(0.18 0.012 262)",
    mutedForeground: "oklch(0.47 0.013 262)",
    primary: "oklch(0.54 0.18 264)",
    primaryForeground: "oklch(0.99 0 0)",
    destructive: "oklch(0.54 0.2 22)",
    live: "oklch(0.48 0.14 152)",
    active: "oklch(0.49 0.15 245)",
    warn: "oklch(0.55 0.14 70)",
  },
  radius: {
    sm: "4px",
    md: "6px",
    lg: "8px",
  },
} as const;
