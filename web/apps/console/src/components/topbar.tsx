import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { Columns3, List, Menu, RefreshCw, Search, X } from "lucide-react";
import type { RefObject } from "react";

export type IssueLayoutMode = "board" | "list";

interface TopbarProps {
  title: string;
  showLayoutToggle: boolean;
  layoutMode: IssueLayoutMode;
  selectedProject: string;
  search: string;
  searchInputRef: RefObject<HTMLInputElement | null>;
  connected: boolean;
  connLabel: string;
  autoRefresh: boolean;
  syncing: boolean;
  pollIntervalMs: number;
  onToggleSidebar: () => void;
  onLayoutModeChange: (mode: IssueLayoutMode) => void;
  onClearProject: () => void;
  onSearchChange: (value: string) => void;
  onToggleAutoRefresh: () => void;
  onRefresh: () => void;
}

export function Topbar({
  title,
  showLayoutToggle,
  layoutMode,
  selectedProject,
  search,
  searchInputRef,
  connected,
  connLabel,
  autoRefresh,
  syncing,
  pollIntervalMs,
  onToggleSidebar,
  onLayoutModeChange,
  onClearProject,
  onSearchChange,
  onToggleAutoRefresh,
  onRefresh,
}: TopbarProps) {
  return (
    <header className="sticky top-0 z-10 flex h-12 shrink-0 items-center justify-between gap-3 border-b border-border bg-page-canvas px-4">
      <div className="flex min-w-0 items-center gap-3">
        <Button
          variant="ghost"
          size="icon"
          className="lg:hidden"
          onClick={onToggleSidebar}
          aria-label="Toggle workspace sidebar"
        >
          <Menu className="h-4 w-4" />
        </Button>

        <h1 className="truncate text-body font-semibold tracking-tight text-foreground">{title}</h1>

        {selectedProject ? (
          <button type="button" onClick={onClearProject} className="cursor-pointer">
            <Badge variant="accent" className="font-mono">
              {selectedProject}
              <X className="h-3 w-3" />
            </Badge>
          </button>
        ) : null}

        {showLayoutToggle ? (
          <div
            role="tablist"
            aria-label="Issue layout mode"
            className="inline-flex items-center rounded-lg bg-muted/60 p-0.5"
          >
            <button
              type="button"
              role="tab"
              aria-selected={layoutMode === "board"}
              onClick={() => onLayoutModeChange("board")}
              className={cn(
                "inline-flex h-6 cursor-pointer items-center gap-1.5 rounded-md px-2 text-caption font-medium transition-[background-color,color] duration-150",
                layoutMode === "board"
                  ? "bg-surface text-foreground shadow-[var(--surface-shadow)]"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              <Columns3 className="h-3.5 w-3.5" />
              Board
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={layoutMode === "list"}
              onClick={() => onLayoutModeChange("list")}
              className={cn(
                "inline-flex h-6 cursor-pointer items-center gap-1.5 rounded-md px-2 text-caption font-medium transition-[background-color,color] duration-150",
                layoutMode === "list"
                  ? "bg-surface text-foreground shadow-[var(--surface-shadow)]"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              <List className="h-3.5 w-3.5" />
              List
            </button>
          </div>
        ) : null}
      </div>

      <div className="flex items-center gap-2">
        <div className="relative flex items-center">
          <Search className="pointer-events-none absolute left-2.5 h-3.5 w-3.5 text-faint-foreground" />
          <input
            ref={searchInputRef}
            type="search"
            value={search}
            onChange={(e) => onSearchChange(e.target.value)}
            placeholder="Filter…"
            aria-label="Filter issues and runs"
            className="h-7 w-24 rounded-md bg-muted/50 pl-8 pr-2.5 text-caption text-foreground placeholder:text-faint-foreground transition-[width,background-color] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] hover:bg-muted/80 focus:w-40 sm:w-36 sm:focus:w-52 focus:bg-surface focus:outline-none focus:ring-1 focus:ring-ring"
          />
        </div>

        <div className="hidden items-center gap-1.5 px-2 text-micro text-muted-foreground md:flex">
          <span
            className={cn(
              "h-1.5 w-1.5 rounded-full",
              connected ? "bg-[var(--state-live)]" : "bg-[var(--state-danger)]",
            )}
          />
          <span className="font-mono tabular-nums">{connLabel}</span>
        </div>

        <Button
          variant={autoRefresh ? "secondary" : "ghost"}
          size="sm"
          onClick={onToggleAutoRefresh}
          title={`Toggle live polling (currently every ${Math.round(pollIntervalMs / 1000)}s)`}
        >
          <span
            className={cn(
              "h-1.5 w-1.5 rounded-full",
              autoRefresh ? "bg-[var(--state-live)]" : "bg-faint-foreground",
            )}
          />
          {autoRefresh ? `Live ${Math.round(pollIntervalMs / 1000)}s` : "Paused"}
        </Button>

        <Button
          variant="ghost"
          size="icon"
          onClick={onRefresh}
          title="Refresh now (R)"
          aria-label="Refresh"
        >
          <RefreshCw className={cn("h-3.5 w-3.5", syncing && "animate-spin")} />
        </Button>
      </div>
    </header>
  );
}
