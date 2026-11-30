import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { ThemeMode } from "@/hooks/use-theme";
import { cn } from "@/lib/utils";
import { Menu, Moon, RefreshCw, Sun, X } from "lucide-react";
import type { RefObject } from "react";

interface TopbarProps {
  title: string;
  selectedProject: string;
  search: string;
  searchInputRef: RefObject<HTMLInputElement | null>;
  connected: boolean;
  connLabel: string;
  autoRefresh: boolean;
  theme: ThemeMode;
  onToggleSidebar: () => void;
  onClearProject: () => void;
  onSearchChange: (value: string) => void;
  onToggleAutoRefresh: () => void;
  onRefresh: () => void;
  onToggleTheme: () => void;
}

export function Topbar({
  title,
  selectedProject,
  search,
  searchInputRef,
  connected,
  connLabel,
  autoRefresh,
  theme,
  onToggleSidebar,
  onClearProject,
  onSearchChange,
  onToggleAutoRefresh,
  onRefresh,
  onToggleTheme,
}: TopbarProps) {
  return (
    <header className="sticky top-0 z-10 flex h-11 shrink-0 items-center justify-between gap-3 border-b border-border bg-background px-4">
      <div className="flex min-w-0 items-center gap-2">
        <Button
          variant="ghost"
          size="icon"
          className="lg:hidden"
          onClick={onToggleSidebar}
          aria-label="Toggle sidebar"
        >
          <Menu className="h-4 w-4" />
        </Button>
        <span className="text-muted-foreground">Kobo</span>
        <span className="text-muted-foreground">/</span>
        <h1 className="truncate text-[13.5px] font-semibold">{title}</h1>
        {selectedProject ? (
          <button type="button" onClick={onClearProject} className="cursor-pointer">
            <Badge variant="accent" className="font-mono">
              {selectedProject}
              <X className="h-3 w-3" />
            </Badge>
          </button>
        ) : null}
      </div>

      <div className="flex items-center gap-2">
        <Input
          ref={searchInputRef}
          type="search"
          value={search}
          onChange={(e) => onSearchChange(e.target.value)}
          placeholder="Filter… (/)"
          className="w-44 transition-[width] focus:w-56"
          aria-label="Filter tickets and logs"
        />

        <div className="hidden items-center gap-1.5 rounded-full border border-border px-2.5 py-0.5 text-[11.5px] text-muted-foreground sm:flex">
          <span
            className={cn(
              "h-1.5 w-1.5 rounded-full",
              connected ? "bg-[var(--state-live)]" : "bg-[var(--state-danger)]",
            )}
          />
          <span className="font-mono">{connLabel}</span>
        </div>

        <Button
          variant={autoRefresh ? "secondary" : "ghost"}
          size="sm"
          onClick={onToggleAutoRefresh}
          title="Toggle 5s auto-refresh"
        >
          Auto 5s
        </Button>
        <Button
          variant="ghost"
          size="icon"
          onClick={onRefresh}
          title="Refresh now (R)"
          aria-label="Refresh"
        >
          <RefreshCw className="h-3.5 w-3.5" />
        </Button>
        <Button
          variant="ghost"
          size="icon"
          onClick={onToggleTheme}
          title="Toggle theme (T)"
          aria-label="Toggle theme"
        >
          {theme === "dark" ? <Sun className="h-3.5 w-3.5" /> : <Moon className="h-3.5 w-3.5" />}
        </Button>
      </div>
    </header>
  );
}
