import type { ThemeMode } from "@/hooks/use-theme";
import { cn } from "@/lib/utils";
import type { AuthUser } from "@kobo/sdk";
import { Activity, Bot, Command, Inbox, Layers, LogOut, Moon, Sun, Terminal } from "lucide-react";

export type ConsoleView = "pipeline" | "gates" | "gateway" | "incidents" | "receipts";

interface AppRailProps {
  view: ConsoleView;
  pendingGates: number;
  openIncidents: number;
  theme: ThemeMode;
  authUser?: AuthUser | null;
  authMode?: "github-oauth" | "local";
  onSelectView: (view: ConsoleView) => void;
  onOpenCommand: () => void;
  onToggleTheme: () => void;
}

const RAIL_ITEMS: {
  id: ConsoleView;
  label: string;
  shortcut: string;
  icon: typeof Layers;
}[] = [
  { id: "pipeline", label: "Issues", shortcut: "1", icon: Layers },
  { id: "gates", label: "Inbox / Human Gates", shortcut: "2", icon: Inbox },
  { id: "gateway", label: "Agents & Runtimes", shortcut: "3", icon: Bot },
  { id: "incidents", label: "Autopilots & Ops", shortcut: "4", icon: Activity },
  { id: "receipts", label: "Execution Runs", shortcut: "5", icon: Terminal },
];

export function AppRail({
  view,
  pendingGates,
  openIncidents,
  theme,
  authUser,
  authMode,
  onSelectView,
  onOpenCommand,
  onToggleTheme,
}: AppRailProps) {
  return (
    <nav
      aria-label="Primary rail navigation"
      className="flex w-[52px] shrink-0 flex-col items-center justify-between bg-app-shell py-3 select-none"
    >
      <div className="flex flex-col items-center gap-2.5">
        <button
          type="button"
          onClick={() => onSelectView("pipeline")}
          title="Kobo Studio"
          className="grid h-8 w-8 cursor-pointer place-items-center rounded-lg bg-primary text-label font-bold text-primary-foreground shadow-[var(--surface-shadow)] transition-transform duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] active:scale-[0.95]"
        >
          工
        </button>

        <div className="h-px w-5 bg-border" />

        <div className="flex flex-col items-center gap-1">
          {RAIL_ITEMS.map((item) => {
            const Icon = item.icon;
            const active = view === item.id;
            const showAmberDot = item.id === "gates" && pendingGates > 0;
            const showRedDot = item.id === "incidents" && openIncidents > 0;
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => onSelectView(item.id)}
                title={`${item.label} (${item.shortcut})`}
                aria-label={item.label}
                aria-current={active ? "page" : undefined}
                className={cn(
                  "relative grid h-9 w-9 cursor-pointer place-items-center rounded-lg transition-[background-color,color,transform] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] active:scale-[0.96]",
                  active
                    ? "bg-surface-selected text-foreground"
                    : "text-muted-foreground hover:bg-surface-hover/70 hover:text-foreground",
                )}
              >
                <Icon className="h-[17px] w-[17px] stroke-[1.75]" />
                {showAmberDot ? (
                  <span className="absolute right-1.5 top-1.5 h-2 w-2 rounded-full bg-[var(--state-warn)] ring-2 ring-app-shell" />
                ) : null}
                {showRedDot ? (
                  <span className="absolute right-1.5 top-1.5 h-2 w-2 rounded-full bg-[var(--state-danger)] ring-2 ring-app-shell" />
                ) : null}
              </button>
            );
          })}
        </div>
      </div>

      <div className="flex flex-col items-center gap-1.5">
        <button
          type="button"
          onClick={onOpenCommand}
          title="Command Palette (⌘K)"
          aria-label="Open command palette"
          className="grid h-8 w-8 cursor-pointer place-items-center rounded-lg text-muted-foreground transition-[background-color,color,transform] duration-150 active:scale-[0.96] hover:bg-surface-hover/70 hover:text-foreground"
        >
          <Command className="h-4 w-4 stroke-[1.75]" />
        </button>

        <button
          type="button"
          onClick={onToggleTheme}
          title="Toggle Theme (T)"
          aria-label="Toggle theme"
          className="grid h-8 w-8 cursor-pointer place-items-center rounded-lg text-muted-foreground transition-[background-color,color,transform] duration-150 active:scale-[0.96] hover:bg-surface-hover/70 hover:text-foreground"
        >
          {theme === "dark" ? (
            <Sun className="h-4 w-4 stroke-[1.75]" />
          ) : (
            <Moon className="h-4 w-4 stroke-[1.75]" />
          )}
        </button>

        {authUser ? (
          <div className="mt-1 flex flex-col items-center gap-1.5">
            {authUser.avatar_url ? (
              <img
                src={authUser.avatar_url}
                alt={authUser.login}
                title={`Signed in as @${authUser.login}`}
                className="h-7 w-7 rounded-full ring-1 ring-inset ring-[var(--image-outline)]"
              />
            ) : (
              <span
                title={`Signed in as @${authUser.login}`}
                className="grid h-7 w-7 place-items-center rounded-full bg-surface font-mono text-micro font-semibold ring-1 ring-inset ring-[var(--image-outline)]"
              >
                {authUser.login.slice(0, 2).toUpperCase()}
              </span>
            )}
            {authMode === "github-oauth" ? (
              <a
                href="/auth/logout"
                title="Sign out"
                aria-label="Sign out"
                className="grid h-7 w-7 place-items-center rounded-lg text-muted-foreground transition-colors duration-150 hover:bg-surface-hover/70 hover:text-foreground"
              >
                <LogOut className="h-3.5 w-3.5" />
              </a>
            ) : null}
          </div>
        ) : null}
      </div>
    </nav>
  );
}
