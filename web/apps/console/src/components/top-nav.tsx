import type { ThemeMode } from "@/hooks/use-theme";
import { cn } from "@/lib/utils";
import type { AuthUser } from "@kobo/sdk";
import { Loader2, LogOut, Moon, Play, Plus, RefreshCw, Search, Sun } from "lucide-react";

export type ConsoleView = "pipeline" | "gates" | "gateway" | "incidents" | "receipts";

export const VIEW_TABS: { id: ConsoleView; label: string }[] = [
  { id: "pipeline", label: "Issues" },
  { id: "gates", label: "Inbox" },
  { id: "gateway", label: "Agents" },
  { id: "incidents", label: "Ops" },
  { id: "receipts", label: "Runs" },
];

interface TopNavProps {
  view: ConsoleView;
  /** Shown next to a tab only when it asks for attention (pending gates, open incidents). */
  badges: Partial<Record<ConsoleView, number>>;
  theme: ThemeMode;
  syncing: boolean;
  loopTriggering: boolean;
  authUser?: AuthUser | null;
  authMode?: "github-oauth" | "local";
  onSelectView: (view: ConsoleView) => void;
  onOpenCommand: () => void;
  onOpenComposer: () => void;
  onTriggerLoop: () => void;
  onRefresh: () => void;
  onToggleTheme: () => void;
}

const iconBtn =
  "grid h-8 w-8 shrink-0 cursor-pointer place-items-center rounded-lg text-muted-foreground transition-colors duration-150 hover:bg-surface-hover hover:text-foreground disabled:opacity-45";

/** One bar: brand, the five views as a segmented control, and the few global actions. */
export function TopNav(p: TopNavProps) {
  return (
    <header className="flex h-14 shrink-0 items-center gap-3 px-3 sm:px-5">
      <button
        type="button"
        onClick={() => p.onSelectView("pipeline")}
        className="flex shrink-0 cursor-pointer items-center gap-2"
      >
        <span className="grid h-7 w-7 place-items-center rounded-lg bg-primary text-label font-bold text-primary-foreground">
          工
        </span>
        <span className="hidden text-title-sm font-semibold tracking-tight sm:inline">kobo</span>
      </button>

      <nav
        aria-label="Views"
        className="scrollbar-slim mx-auto flex min-w-0 items-center gap-0.5 overflow-x-auto rounded-xl bg-[var(--seg-track)] p-1"
      >
        {VIEW_TABS.map((t) => {
          const active = p.view === t.id;
          const badge = p.badges[t.id] ?? 0;
          return (
            <button
              key={t.id}
              type="button"
              onClick={() => p.onSelectView(t.id)}
              aria-current={active ? "page" : undefined}
              className={cn(
                "inline-flex h-8 shrink-0 cursor-pointer items-center gap-1.5 rounded-lg px-3 text-body transition-[background-color,color] duration-150 sm:px-4",
                active
                  ? "bg-surface text-foreground shadow-[var(--surface-shadow)]"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              {t.label}
              {badge > 0 ? (
                <span
                  className={cn(
                    "rounded-full px-1.5 text-micro font-medium tabular-nums",
                    t.id === "incidents"
                      ? "bg-[var(--state-danger-soft)] text-[var(--state-danger)]"
                      : "bg-[var(--state-warn-soft)] text-[var(--state-warn)]",
                  )}
                >
                  {badge}
                </span>
              ) : null}
            </button>
          );
        })}
      </nav>

      <div className="flex shrink-0 items-center gap-0.5">
        <button
          type="button"
          onClick={p.onOpenComposer}
          className="hidden h-8 cursor-pointer items-center gap-1.5 rounded-lg px-2.5 text-label font-medium text-foreground transition-colors duration-150 hover:bg-surface-hover md:inline-flex"
        >
          <Plus className="h-4 w-4" />
          New request
        </button>
        <button
          type="button"
          onClick={p.onTriggerLoop}
          disabled={p.loopTriggering}
          title="Run the factory loop now"
          aria-label="Run the factory loop now"
          className={cn(iconBtn, "hidden md:grid")}
        >
          {p.loopTriggering ? (
            <Loader2 className="h-4 w-4 animate-spin" />
          ) : (
            <Play className="h-4 w-4" />
          )}
        </button>
        <button
          type="button"
          onClick={p.onOpenCommand}
          title="Search and commands (⌘K)"
          aria-label="Search and commands"
          className={iconBtn}
        >
          <Search className="h-4 w-4" />
        </button>
        <button
          type="button"
          onClick={p.onRefresh}
          title="Refresh (R)"
          aria-label="Refresh"
          className={cn(iconBtn, "hidden sm:grid")}
        >
          <RefreshCw className={cn("h-4 w-4", p.syncing && "animate-spin")} />
        </button>
        <button
          type="button"
          onClick={p.onToggleTheme}
          title="Toggle theme (T)"
          aria-label="Toggle theme"
          className={iconBtn}
        >
          {p.theme === "dark" ? <Sun className="h-4 w-4" /> : <Moon className="h-4 w-4" />}
        </button>
        {p.authUser && p.authMode === "github-oauth" ? (
          <a
            href="/auth/logout"
            title={`Signed in as @${p.authUser.login} — sign out`}
            aria-label="Sign out"
            className={cn(iconBtn, "hidden sm:grid")}
          >
            <LogOut className="h-4 w-4" />
          </a>
        ) : null}
      </div>
    </header>
  );
}
